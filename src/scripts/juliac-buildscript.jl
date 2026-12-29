# This file is a part of Julia. License is MIT: https://julialang.org/license

# Script to run in the process that generates juliac's object file output

const HAS_DEINIT_API = isdefined(Base, :__init_build)
const HAS_IMAGE_EMISSION_API = isdefined(Base.Compiler, :write_image!)

# `--trim` modes, with the values of the `trim` option of older Julia versions
const TRIM_NO = 0x00
const TRIM_SAFE = 0x01
const TRIM_UNSAFE = 0x02
const TRIM_UNSAFE_WARN = 0x03

# Initialize some things not usually initialized when output is requested
if !HAS_DEINIT_API
    Sys.__init__()
    Base.reinit_stdio()
    Base.init_depot_path()
    Base.init_load_path()
    Base.init_active_project()
    if Base.get_bool_env("JULIA_USE_FLISP_PARSER", false) === false
        Base.JuliaSyntax.enable_in_core!()
    end
    task = current_task()
    task.rngState0 = 0x5156087469e170ab
    task.rngState1 = 0x7431eaead385992c
    task.rngState2 = 0x503e1d32781c2608
    task.rngState3 = 0x3a77f7189200c20b
    task.rngState4 = 0x5502376d099035ae
end
uuid_tuple = (UInt64(0), UInt64(0))
ccall(:jl_set_module_uuid, Cvoid, (Any, NTuple{2, UInt64}), Base.__toplevel__, uuid_tuple)

# Parse named arguments (avoid soft scope issues by using a `let` block)
#
# Recognized flags:
#   --source <path>              : Required. Source file or package directory to load.
#   --output-<type>              : One of: exe | lib | sysimage | o | bc. Controls entrypoint setup.
#   --compile-ccallable          : Export ccallable entrypoints (for shared libraries).
#   --use-loaded-libs            : Enable Libdl.dlopen override to reuse existing loads.
#   --scripts-dir <path>         : Directory containing build helper scripts.
#   --export-abi <path>          : Emit JSON ABI spec
#   --trim=<mode>                : One of: no | safe | unsafe | unsafe-warn. Trims the image.
source_path, output_type, add_ccallables, use_loaded_libs, scripts_dir, export_abi, trim_mode = let
    source_path = ""
    output_type = ""
    add_ccallables = false
    use_loaded_libs = false
    scripts_dir = abspath(dirname(PROGRAM_FILE))
    export_abi = nothing
    # Julia versions that write the image at exit take `--trim` themselves
    trim_mode = :trim in fieldnames(typeof(Base.JLOptions())) ? UInt8(Base.JLOptions().trim) : TRIM_NO
    it = Iterators.Stateful(ARGS)
    for arg in it
        if startswith(arg, "--source=")
            source_path = split(arg, "=", limit=2)[2]
        elseif arg == "--source"
            nextarg = popfirst!(it)
            nextarg === nothing && error("Missing value for --source")
            source_path = nextarg
        elseif startswith(arg, "--scripts-dir=")
            scripts_dir = split(arg, "=", limit=2)[2]
        elseif arg == "--scripts-dir"
            nextarg = popfirst!(it)
            nextarg === nothing && error("Missing value for --scripts-dir")
            scripts_dir = nextarg
        elseif arg == "--output-exe" || arg == "--output-lib" || arg == "--output-sysimage" || arg == "--output-o" || arg == "--output-bc"
            output_type = arg
        elseif arg == "--compile-ccallable" || arg == "--add-ccallables"
            add_ccallables = true
        elseif arg == "--use-loaded-libs"
            use_loaded_libs = true
        elseif arg == "--export-abi"
            export_abi = popfirst!(it)
        elseif startswith(arg, "--trim=")
            mode = split(arg, "=", limit=2)[2]
            trim_mode = mode == "no" ? TRIM_NO :
                        mode == "safe" ? TRIM_SAFE :
                        mode == "unsafe" ? TRIM_UNSAFE :
                        mode == "unsafe-warn" ? TRIM_UNSAFE_WARN :
                        error("Invalid --trim mode: $mode")
        end
    end
    source_path == "" && error("Missing required --source <path>")
    (source_path, output_type, add_ccallables, use_loaded_libs, scripts_dir, export_abi, trim_mode)
end

# Load user code

import Base.Experimental.entrypoint

# for use as C main if needed
function _main(argc::Cint, argv::Ptr{Ptr{Cchar}})::Cint
    args = ccall(:jl_set_ARGS, Any, (Cint, Ptr{Ptr{Cchar}}), argc, argv)::Vector{String}
    setglobal!(Base, :PROGRAM_FILE, args[1])
    popfirst!(args)
    append!(Base.ARGS, args)
    exit(Main.main(args))
end

# Resolve the package name from a project file's `name` entry
function get_pkgname(source_path)
    pkgname = nothing
    for project_name in Base.project_names
        path = joinpath(source_path, project_name)
        if isfile(path)
            name = get(Base.parsed_toml(path), "name", nothing)
            if name !== nothing
                return Symbol(name::String)
            end
        end
    end
    return nothing
end

let usermod
    if isdir(source_path)
        pkgname = get_pkgname(source_path)
        pkgname === nothing && error("Could not determine a package name: no `name` entry in a Project.toml under \"$source_path\"")
        Base.eval(Main, :(using $pkgname))
        Core.@latestworld
        usermod = getglobal(Main, pkgname)
    else
        include_result = Base.include(Main, source_path)
        usermod = Main
    end
    Core.@latestworld
    if output_type == "--output-exe"
        if usermod !== Main && isdefined(usermod, :main)
            Base.eval(Main, :(import $pkgname.main))
        end
        Core.@latestworld
        have_cmain = false
        if isdefined(Main, :main)
            for m in methods(Main.main)
                if isdefined(m, :ccallable)
                    # TODO: possibly check signature and return type
                    have_cmain = true
                    break
                end
            end
        end
        if !have_cmain
            if Base.should_use_main_entrypoint()
                if hasmethod(Main.main, Tuple{Vector{String}})
                    entrypoint(_main, (Cint, Ptr{Ptr{Cchar}}))
                    Base._ccallable("main", Cint, Tuple{typeof(_main), Cint, Ptr{Ptr{Cchar}}})
                else
                    error("`@main` must accept a `Vector{String}` argument.")
                end
            else
                error("To generate an executable a `@main` function must be defined.")
            end
        end
    end
    #entrypoint(join, (Base.GenericIOBuffer{Memory{UInt8}}, Array{Base.SubString{String}, 1}, String))
    #entrypoint(join, (Base.GenericIOBuffer{Memory{UInt8}}, Array{String, 1}, Char))
    if add_ccallables
        if isdefined(Base.Compiler, :add_ccallable_entrypoints!)
            Base.Compiler.add_ccallable_entrypoints!()
        else
            ccall(:jl_add_ccallable_entrypoints, Cvoid, ())
        end
    end
end

if export_abi !== nothing
    include(joinpath(@__DIR__, "..", "abi_export.jl"))
    Core.@latestworld
    open(export_abi, "w") do io
        write_abi_metadata(io)
    end
end

# Run the verifier in the current world (before build-script modifications),
# so that error messages and types print in their usual way.
verify_world = Base.get_world_counter()
if !HAS_IMAGE_EMISSION_API
    Core.Compiler._verify_trim_world_age[] = verify_world
end

# The patches applied below invalidate much of the compiled code in Base and the frontend.
# Everything from here on runs in the world from before them, so that none of that code has
# to be compiled again. Only the image itself is inferred in the latest world.
const toplevel_eval =
    isdefined(Core, :_toplevel_eval) && Core._toplevel_eval !== nothing ? Core._toplevel_eval : Core.eval

# Like `@eval mod ex`, but keep running the frontend in the world from before the patches.
macro patch(mod, ex)
    return Expr(:call, Base.invoke_in_world, :build_world, toplevel_eval, esc(mod),
                esc(Expr(:quote, ex)))
end

function include_patches(name)
    path = joinpath(scripts_dir, name)
    for ex in Meta.parseall(read(path, String); filename = path).args
        ex isa LineNumberNode || toplevel_eval(Main, ex)
    end
end

function prepare_image()
    if trim_mode != TRIM_NO
        # the patches to Base invalidate the most code, so they come last
        include_patches("juliac-trim-stdlib.jl")
        include_patches("juliac-trim-base.jl")
    end

    # Optionally install Libdl overrides to reuse existing loaded libs on absolute dlopen
    use_loaded_libs && include_patches("juliac-libdl-overrides.jl")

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

    if trim_mode != TRIM_NO
        toplevel_eval(Base, quote
            invokelatest_trimmed(f, args...; kwargs...) = f(args...; kwargs...)
            const invokelatest = invokelatest_trimmed
        end)
    end
    return nothing
end

function verify_trim(code, verify_world::UInt)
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
function write_compiler_output()
    # Julia calls these in the latest world when it exits, where they would be inferred again.
    # Lowered here, since the frontend cannot be used after `__finish_build`.
    exit_stubs = Meta.lower(Base, :(_postoutput() = nothing; _atexit(exitcode::Cint) = nothing))
    prepare_image()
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
    code = Compiler.collect_and_infer_code(inference_worlds(trim); trim, compile_all)

    # Check that the code can be trimmed, in the world from before the overrides above
    verify_trim(code, verify_world)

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

const build_world = Base.get_world_counter()
if HAS_IMAGE_EMISSION_API
    # Julia calls this in place of its default pipeline, once this script returns
    var"#__write_compiler_output__#" = () -> Base.invoke_in_world(build_world, write_compiler_output)
else
    Base.invoke_in_world(build_world, prepare_image)
end
