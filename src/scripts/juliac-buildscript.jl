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

# The hooks that loaded packages and package extensions define
function find_hooks(name::Symbol)
    hooks = Any[]
    for m in Base.loaded_modules_array()
        m !== Main && isdefined(m, name) || continue
        hook = getglobal(m, name)
        # A package can import another package's hook.
        any(h -> h === hook, hooks) || push!(hooks, hook)
    end
    return hooks
end

hook_owner(hook) = Base.moduleroot(parentmodule(typeof(hook)))

# What changes if code is added to the program
program_state() = (Base.get_world_counter(), length(Base.Compiler._entrypoint_mis))

function run_finalize_hooks(hooks::Vector{Any}, code, usermod::Module)
    items = code.codeinfos
    pairs = Tuple{Core.CodeInstance,Core.CodeInfo}[
        (items[i], items[i+1]) for i in 1:length(items)-1
        if items[i] isa Core.CodeInstance && items[i+1] isa Core.CodeInfo]
    for hook in hooks
        state = program_state()
        try
            hook(pairs, usermod)
        catch e
            println(stderr, "ERROR: `__juliac_finalize__` hook from ", hook_owner(hook), " failed:")
            showerror(stderr, e, catch_backtrace())
            println(stderr)
            exit(1)
        end
        if program_state() != state
            println(stderr, "ERROR: `__juliac_finalize__` hook from ", hook_owner(hook),
                    " changed the program, which only `__juliac_prepare__` can do")
            exit(1)
        end
    end
    return nothing
end

usermod, program_modified = let usermod
    modifier = nothing # the hook that changed the program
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

    # Hooks can load packages, which can have hooks too. Hold finalizers on this thread from
    # before the first hook until `write_compiler_output` checks `program_state()` (unless no
    # hook changes the program), so a finalizer can't run inside a hook or while JuliaC applies
    # its overrides below and slip past the check.
    called = Any[]
    max_rounds = 4
    holding_finalizers = false
    while HAS_IMAGE_EMISSION_API && trim_mode != TRIM_NO
        Core.@latestworld
        hooks = filter(hook -> !any(h -> h === hook, called), find_hooks(:__juliac_prepare__))
        isempty(hooks) && break
        max_rounds == 0 && error("`__juliac_prepare__` hooks keep loading packages with other hooks")
        max_rounds -= 1
        if !holding_finalizers
            GC.enable_finalizers(false)
            holding_finalizers = true
        end
        for hook in hooks
            push!(called, hook)
            state = program_state()
            try
                Base.invokelatest(hook, usermod)
            catch
                @error "`__juliac_prepare__` hook from $(hook_owner(hook)) failed"
                rethrow()
            end
            program_state() == state && continue
            # Hooks compile code for the program as it was loaded, so they would miss what
            # another hook changes.
            modifier === nothing ||
                error("`__juliac_prepare__` hooks from both $(hook_owner(modifier)) and $(hook_owner(hook)) changed the program, but only one can")
            modifier = hook
        end
    end
    holding_finalizers && modifier === nothing && GC.enable_finalizers(true)
    usermod, modifier !== nothing
end

if export_abi !== nothing
    include(joinpath(@__DIR__, "..", "abi_export.jl"))
    Core.@latestworld
    open(export_abi, "w") do io
        write_abi_metadata(io)
    end
end

finalize_hooks = HAS_IMAGE_EMISSION_API && trim_mode != TRIM_NO ?
    find_hooks(:__juliac_finalize__) : Any[]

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
    function check_program_state(state, msg)
        program_state() == state && return
        Core._call_in_world(verify_world, println, stderr, "ERROR: ", msg)
        exit(1)
    end
    state = program_state()
    program_modified && GC.enable_finalizers(true)

    # Run the `atexit` hooks + undo changes to Base's heap due to `__init__` etc.
    # (This must happen before waiting for scheduler quiescence)
    Base.__finish_build()

    # Run the pending finalizers, then keep finalizers from starting more work, or from
    # changing the program once its code is collected
    if isdefined(Compiler, :wait_and_disable_finalizers)
        Compiler.wait_and_disable_finalizers()
    else
        Compiler.wait_for_other_tasks()
        GC.gc()
        GC.enable_finalizers(false)
        Compiler.wait_for_other_tasks()
    end

    trim = trim_mode != TRIM_NO
    program_modified && check_program_state(state,
        "`atexit` hooks or finalizers changed the program after a `__juliac_prepare__` hook did")

    compile_all = opts.compile_enabled == Base.JL_OPTIONS_COMPILE_ALL
    code = Compiler.collect_and_infer_code(inference_worlds(trim); trim, compile_all)

    # Let hooks complete the program, in the world from before the overrides above
    if !isempty(finalize_hooks)
        state = program_state()
        Core._call_in_world(verify_world, run_finalize_hooks, finalize_hooks, code, usermod)
        Compiler.wait_for_other_tasks()
        check_program_state(state, "a task started by a `__juliac_finalize__` hook changed the program")
    end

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

# IMPORTANT: This must be the LAST code in this file. Do not add anything below it.
#
# Rebinding `invokelatest` invalidates the frontend's entrypoints, so lowering any code after
# this point (even a function definition) has to re-infer all of JuliaLowering, which is slow.
if trim_mode != 0
    @eval Base begin
        invokelatest_trimmed(f, args...; kwargs...) = f(args...; kwargs...)
        const invokelatest = invokelatest_trimmed
    end
end
