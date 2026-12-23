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
#   --collect-hook-file <path>   : Internal serialized API hook transport.
#   --verbose                    : Report discovered collection hooks.
#   --trim=<mode>                : One of: no | safe | unsafe | unsafe-warn. Trims the image.
source_path, output_type, add_ccallables, use_loaded_libs, scripts_dir, export_abi, trim_mode, __juliac_collect_hook, __juliac_report_hooks = let
    source_path = ""
    output_type = ""
    add_ccallables = false
    use_loaded_libs = false
    scripts_dir = abspath(dirname(PROGRAM_FILE))
    export_abi = nothing
    collect_hook = nothing
    report_hooks = false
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
        elseif arg == "--collect-hook-file"
            collect_hook = popfirst!(it)
        elseif arg == "--verbose"
            report_hooks = true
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
    (source_path, output_type, add_ccallables, use_loaded_libs, scripts_dir, export_abi, trim_mode, collect_hook, report_hooks)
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

__juliac_collect_hook !== nothing && !HAS_IMAGE_EMISSION_API && error("collect_hook requires Julia 1.14+ (image emission API)")
__juliac_collect_hook !== nothing && trim_mode == TRIM_NO && error("collect_hook requires trimming; use --trim=safe")
if HAS_IMAGE_EMISSION_API && trim_mode != TRIM_NO
    let hooks = Pair{String,Any}[], seen = Set{Module}(), explicit_label = "the function passed as collect_hook"
        function visit(m)
            m in seen && return
            push!(seen, m)
            name = :__collect_hook__
            if isdefined(m, name) && !Base.isdeprecated(m, name) && Base.binding_module(m, name) === m
                f = getglobal(m, name)
                f isa Function || error("Collection hook from $m must be a function")
                any(h -> last(h) === f, hooks) || push!(hooks, string(m) => f)
            end
            for n in names(m; all=true, imported=false)
                isdefined(m, n) && !Base.isdeprecated(m, n) || continue
                v = getglobal(m, n)
                v isa Module && parentmodule(v) === m && visit(v)
            end
        end
        # Package load order includes extensions; owned submodules have sorted binding names.
        foreach(m -> m === Main || visit(m), Base.loaded_modules_array())
        visit(Main)
        # The modules whose `__init__` the image runs when it is loaded
        init_modules() = Set{Module}(m for m in ccall(:jl_image_init_order, Any, (Any,),
            ccall(:jl_image_worklist, Any, ()))::Vector{Any} if isdefined(m, :__init__))
        initial = __juliac_collect_hook !== nothing || !isempty(hooks) ? init_modules() : Set{Module}()
        if __juliac_collect_hook !== nothing
            # Serialization has no initializer; require it without adding a binding in Main.
            ser = Base.require(Base.PkgId(Base.UUID("9e88b42a-f829-5b0c-bbe9-9e923198166b"), "Serialization"))
            hook = try
                Base.invokelatest(ser.deserialize, __juliac_collect_hook)
            catch e
                error("The function passed as collect_hook could not be deserialized; use a package function or a self-contained anonymous function with transferable captures. Caller-defined Main names and types (including submodules) are unavailable: ", sprint(showerror, e))
            end
            added = setdiff(Base.invokelatest(init_modules), initial)
            isempty(added) || error("The function passed as collect_hook added modules with __init__: $(join(added, ", ")). Do that work in a subprocess.")
            any(h -> last(h) === hook, hooks) || push!(hooks, explicit_label => hook)
        end
        if !isempty(hooks)
            dispatched(m) = (match = Base._which(m.sig; raise=false); match !== nothing && match.method === m)
            cmethods = Method[]  # only the currently dispatched C entry methods
            Base.Compiler.visit(m -> (isdefined(m, :ccallable) && dispatched(m) && push!(cmethods, m); true), Core.methodtable)
            __juliac_report_hooks && foreach(h -> println("Collection hook: ", first(h)), hooks)
            entrypoints = Base.Compiler._entrypoint_mis
            for pass in 1:4
                # Collecting adds every `__init__` to the entry points. Undo that: the trim overrides
                # below replace some of those methods, and the final collection adds the current ones.
                nentrypoints = length(entrypoints)
                code = Base.Compiler.collect_and_infer_code(UInt[Base.get_world_counter()]; trim=true, compile_all=false)
                resize!(entrypoints, nentrypoints)
                again = false
                for (label, hook) in hooks
                    try
                        requested = Base.invokelatest(hook, code)
                        requested isa Bool || error("must return Bool")
                        added = setdiff(Base.invokelatest(init_modules), initial)
                        isempty(added) || error("added modules with __init__: $(join(added, ", ")). Do that work in a subprocess.")
                        all(dispatched, cmethods) || error("replaced an @ccallable method; keep C entry methods unchanged.")
                        requested && pass == 4 && error("requested another collection after 4 passes")
                        again |= requested
                    catch e
                        error(label == explicit_label ? "The function passed as collect_hook" : "Collection hook from $label",
                              " failed: ", sprint(showerror, e))
                    end
                end
                again || break
            end
        end
    end
end

# Run the verifier in the current world (before build-script modifications),
# so that error messages and types print in their usual way.
verify_world = Base.get_world_counter()
if !HAS_IMAGE_EMISSION_API
    Core.Compiler._verify_trim_world_age[] = verify_world
end

if trim_mode != 0
    include(joinpath(scripts_dir, "juliac-trim-base.jl"))
    include(joinpath(scripts_dir, "juliac-trim-stdlib.jl"))
end

# Optionally install Libdl overrides to reuse existing loaded libs on absolute dlopen
if use_loaded_libs
    include(joinpath(scripts_dir, "juliac-libdl-overrides.jl"))
end

entrypoint(Base.task_done_hook, (Task,))
entrypoint(Base.wait, ())
if isdefined(Base, :poptask)
    entrypoint(Base.poptask, (Base.StickyWorkqueue,))
end
if isdefined(Base, :wait_forever)
    entrypoint(Base.wait_forever, ())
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
    @eval Base begin
        PROGRAM_FILE = ""
    end
    @eval Sys begin
        BINDIR = ""
        STDLIB = ""
    end
end

# rebinding `invokelatest` invalidates the frontend's entrypoints, so keep
# this last to avoid re-inferring JuliaLowering
if trim_mode != 0
    @eval Base begin
        invokelatest_trimmed(f, args...; kwargs...) = f(args...; kwargs...)
        const invokelatest = invokelatest_trimmed
    end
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
    Compiler.write_image!(heap, native; o = path(opts.outputo), bc = path(opts.outputbc))
    GC.enable_finalizers(true)
    return nothing
end

# Julia calls this in place of its default pipeline, once this script returns
if HAS_IMAGE_EMISSION_API
    var"#__write_compiler_output__#" = write_compiler_output
end
