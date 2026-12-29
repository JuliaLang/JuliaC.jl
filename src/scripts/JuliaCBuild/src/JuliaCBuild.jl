# This file is a part of Julia. License is MIT: https://julialang.org/license

"""
The part of `juliac-buildscript.jl` that writes the image. This is a package so that its code,
and the trim verifier, are precompiled instead of being compiled for every image.
"""
module JuliaCBuild

using Base.Experimental: entrypoint

const HAS_DEINIT_API = isdefined(Base, :__init_build)
const HAS_IMAGE_EMISSION_API = isdefined(Base.Compiler, :write_image!)

# `--trim` modes, with the values of the `trim` option of older Julia versions
const TRIM_NO = 0x00
const TRIM_SAFE = 0x01
const TRIM_UNSAFE = 0x02
const TRIM_UNSAFE_WARN = 0x03

# The trim patches invalidate much of the compiled code in Base and the frontend. Everything
# here runs in the world from before them, so that none of that code has to be compiled again.
# Only the image itself is inferred in the latest world.
const build_world = Ref{UInt}(0)

function toplevel_eval(mod::Module, @nospecialize(ex))
    # unlike this, `Core.eval` runs the frontend in the latest world
    f = isdefined(Core, :_toplevel_eval) ? Core._toplevel_eval : nothing
    return f === nothing ? Core.eval(mod, ex) : f(mod, ex)
end

eval_patch(mod::Module, @nospecialize(ex)) =
    Base.invoke_in_world(build_world[], toplevel_eval, mod, ex)

"Like `@eval mod ex`, for use in files loaded by `include_patches`"
macro patch(mod, ex)
    return Expr(:call, eval_patch, esc(mod), esc(Expr(:quote, ex)))
end

function include_patches(scripts_dir::String, name::String)
    path = joinpath(scripts_dir, name)
    for ex in Meta.parseall(read(path, String); filename = path).args
        ex isa LineNumberNode || toplevel_eval(Main, ex)
    end
end

# Limit how many arguments these functions specialize on. They are not `--trim`-compatible if
# they resolve to a Varargs{...} specialization, primarily due to `Core._apply_iterate` having
# no dispatch-resolved form (JuliaLang/julia#57830)
const MAX_ARGS = Pair{Symbol,Int32}[
    :throw_boundserror => 5, :_throw_boundserror_indices => 5, :throw_eachindex_mismatch_indices => 5,
    :print => 10, :println => 10, :print_to_string => 10,
    :_cat => 10, :__cat => 10, :__cat_offset! => 10, :cat_size_shape => 10, :_cat_size_shape => 10,
]
function set_max_args()
    for (name, n) in MAX_ARGS
        isdefined(Base, name) || continue
        setfield!(typeof(getglobal(Base, name)).name, :max_args, n, :monotonic)
    end
end

# As a package, this contains the trim patches as overlays, with Base code inferred with them
const USE_OVERLAYS = HAS_IMAGE_EMISSION_API && parentmodule(@__MODULE__) === @__MODULE__
USE_OVERLAYS && include("overlays.jl")

function prepare_image(trim_mode::UInt8, scripts_dir::String, use_loaded_libs::Bool)
    if trim_mode != TRIM_NO
        # first, since older Julia versions compile Base code again while loading the patches
        set_max_args()
        # the patches to Base invalidate the most code, so they come last
        include_patches(scripts_dir, "juliac-trim-stdlib.jl")
        include_patches(scripts_dir, "juliac-trim-runtime.jl")
        USE_OVERLAYS || include_patches(scripts_dir, "juliac-trim-base.jl")
    end

    # Optionally install Libdl overrides to reuse existing loaded libs on absolute dlopen
    use_loaded_libs && include_patches(scripts_dir, "juliac-libdl-overrides.jl")

    entrypoint(Base.task_done_hook, (Task,))
    entrypoint(Base.wait, ())
    isdefined(Base, :poptask) && entrypoint(Base.poptask, (Base.StickyWorkqueue,))
    # a patch adds this on older Julia versions, so it may not exist in the current world
    if Base.invokelatest(isdefined, Base, :wait_forever)
        entrypoint(Base.invokelatest(getglobal, Base, :wait_forever), ())
    end
    entrypoint(Base.trypoptask, (Base.StickyWorkqueue,))
    entrypoint(Base.checktaskempty, ())

    if !HAS_DEINIT_API
        empty!(Core.ARGS)
        empty!(Base.ARGS)
        empty!(LOAD_PATH)
        empty!(DEPOT_PATH)
        empty!(Base.TOML_CACHE.d)
        Base.TOML.reinit!(Base.TOML_CACHE.p, "")
        Base.ACTIVE_PROJECT[] = nothing
        toplevel_eval(Base, :(PROGRAM_FILE = ""))
        toplevel_eval(Sys, :(BINDIR = ""; STDLIB = ""))
    end

    if trim_mode != TRIM_NO && !USE_OVERLAYS
        toplevel_eval(Base, quote
            invokelatest_trimmed(f, args...; kwargs...) = f(args...; kwargs...)
            const invokelatest = invokelatest_trimmed
        end)
    end
    return nothing
end

function verify_trim(code, trim_mode::UInt8, verify_world::UInt)
    Compiler = Base.Compiler
    trim_mode in (TRIM_SAFE, TRIM_UNSAFE_WARN) || return nothing
    onlywarn = trim_mode == TRIM_UNSAFE_WARN
    try
        Core._call_in_world(verify_world, Compiler.TrimVerifier.verify_typeinf_trim,
                            stderr, code.codeinfos, onlywarn)
    catch e
        e isa Core.TrimFailure || rethrow()
        exit(1)
    end
    return nothing
end

function inference_worlds(trim::Bool)
    latest = Base.get_world_counter()
    compiler_world = unsafe_load(cglobal(:jl_typeinf_world, UInt))
    # An untrimmed image keeps the compiler, so also infer for the compiler's own world
    if trim || compiler_world in (0, latest)
        return UInt[latest]
    end
    return UInt[compiler_world, latest]
end

# Modified version of Compiler.write_compiler_output (default image pipeline) with trim
# verification + image strip features enabled.
function write_compiler_output(trim_mode::UInt8, scripts_dir::String, use_loaded_libs::Bool,
                               verify_world::UInt)
    # Julia calls these in the latest world when it exits, where they would be inferred again.
    # Lowered here, since the frontend cannot be used after `__finish_build`.
    exit_stubs = Meta.lower(Base, :(_postoutput() = nothing; _atexit(exitcode::Cint) = nothing))
    prepare_image(trim_mode, scripts_dir, use_loaded_libs)
    Compiler = Base.Compiler
    opts = Base.JLOptions()
    path(p::Ptr{UInt8}) = p == C_NULL ? nothing : unsafe_string(p)

    # Run the `atexit` hooks + undo changes to Base's heap due to `__init__` etc.
    # (This must happen before waiting for scheduler quiescence)
    Base.__finish_build()

    # Run the pending finalizers, then keep finalizers from starting more work
    Compiler.wait_for_other_tasks()
    GC.gc()
    GC.enable_finalizers(false)
    Compiler.wait_for_other_tasks()

    trim = trim_mode != TRIM_NO
    compile_all = opts.compile_enabled == Base.JL_OPTIONS_COMPILE_ALL
    code = if trim && USE_OVERLAYS
        collect_and_infer_trimmed()
    else
        Compiler.collect_and_infer_code(inference_worlds(trim); trim, compile_all)
    end

    # Check that the code can be trimmed, in the world from before the overrides above
    verify_trim(code, trim_mode, verify_world)

    # a heap with its IR stripped drops the roots of methods
    strip_ir = opts.strip_ir != 0
    native = Compiler.create_native(code; use_method_roots = !strip_ir) # JuliaC always writes native code

    # Emit a combined (no split .ji) image
    heap = Compiler.serialize_heap(code, native; trim, strip_ir,
                                   strip_metadata = opts.strip_metadata != 0)
    # The heap is saved and the `atexit` hooks have run, so these no longer affect anything else
    trim && toplevel_eval(Base, exit_stubs)
    Compiler.write_image!(heap, native; o = path(opts.outputo), bc = path(opts.outputbc))
    GC.enable_finalizers(true)
    trim && Base._postoutput() # still the original here
    return nothing
end

"Call `f(args...)` in the world from before any patches"
function run(f, args...)
    build_world[] = Base.get_world_counter()
    USE_OVERLAYS && invalidate_for_new_methods()
    return Base.invoke_in_world(build_world[], f, args...)
end

if Base.generating_output(#= incremental =# true)
    if HAS_IMAGE_EMISSION_API
        precompile(write_compiler_output, (UInt8, String, Bool, UInt))
        verifier = Base.Compiler.TrimVerifier.verify_typeinf_trim
    else
        precompile(prepare_image, (UInt8, String, Bool))
        verifier = Base.Compiler.verify_typeinf_trim # called by Julia
    end
    # `stderr` has been reset to this type by the time the verifier runs
    USE_OVERLAYS && include("workload.jl")
    precompile(verifier, (Core.CoreSTDERR, Vector{Any}, Bool))
end

end # module JuliaCBuild
