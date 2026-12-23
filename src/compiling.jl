# Lightweight terminal spinner
function _start_spinner(message::String; io::IO=stderr)
    anim_chars = ("◐", "◓", "◑", "◒")
    finished = Ref(false)
    # Detect whether the output supports carriage return animation
    can_tty = io isa Base.TTY
    term = get(ENV, "TERM", "")
    animate = can_tty && term != "dumb"
    task = Threads.@spawn begin
        idx = 1
        t = Timer(0; interval=0.2)
        try
            if !animate
                println(io, message)
                flush(io)
            end
            while !finished[]
                if animate
                    print(io, '\r', anim_chars[idx], ' ', message)
                    flush(io)
                    wait(t)
                    idx = idx == length(anim_chars) ? 1 : idx + 1
                else
                    wait(t)
                end
            end
        finally
            close(t)
            if animate
                print(io, '\r', '✓', ' ', message, '\n')
            else
                print(io, '✓', ' ', message, '\n')
            end
            flush(io)
        end
    end
    return finished, task
end

function _absolutize_paths!(x, base)
    if x isa AbstractDict
        p = get(x, "path", nothing)
        if p isa AbstractString && !isabspath(p)
            x["path"] = abspath(joinpath(base, p))
        end
        for v in values(x)
            _absolutize_paths!(v, base)
        end
    elseif x isa AbstractVector
        for v in values(x)
            _absolutize_paths!(v, base)
        end
    end
end

# Replace `[sources]` with absolute paths, referenced to `basedir`
function absolutize_paths!(project_dir, basedir)
    for f in readdir(project_dir)
        occursin(r"^(Julia)?(Project|Manifest).*\.toml$", f) || continue
        file = joinpath(project_dir, f)
        let data = TOML.parsefile(file)
            _absolutize_paths!(data, basedir)
            open(file, "w") do io
                TOML.print(io, data)
            end
        end
    end
    return nothing
end

function run_with_suppressed_output(cmd::Base.AbstractCmd; quiet::Bool)
    if quiet
        buf = IOBuffer()
        ok = success(pipeline(cmd; stdout=buf, stderr=buf))
        if !ok
            data = take!(buf)
            isempty(data) || write(stderr, data)
        end
        return ok
    else
        return success(pipeline(cmd; stdout, stderr))
    end
end

"""
    c_shim_compile_cmd(recipe::ImageRecipe, csrc, obj) -> Cmd

Command compiling the C shim `csrc` into `obj`: Julia's cflags followed by
`recipe.cflags`, each entry passed to the compiler as one argument.
"""
function c_shim_compile_cmd(recipe::ImageRecipe, csrc::AbstractString, obj::AbstractString)
    cflags = [JuliaConfig.cflags(; framework=false); recipe.cflags]
    return `$(get_compiler_cmd()) $cflags -c $csrc -o $obj`
end

# `Base.julia_cmd` forwards many codegen-relevant args by default. These affect the compiled
# product(s), so we filter them and require these to be passed via `recipe.julia_args` instead.
const SESSION_CODEGEN_OPTIONS = ("--code-coverage", "--track-allocation", "--check-bounds",
                                 "--inline", "--min-optlevel", "--compile=")

# `Base.julia_cmd`, without this session's code generation options (including `-O` and `-g`)
function build_julia_cmd(; kwargs...)
    cmd = Base.julia_cmd(; kwargs...)
    return Cmd(filter(cmd.exec) do arg
        !(any(opt -> startswith(arg, opt), SESSION_CODEGEN_OPTIONS) || occursin(r"^-[Og]\d$", arg))
    end)
end

# Build for the same CPUs as Julia's own system image (Julia 1.13+ only)
function default_cpu_target()
    isdefined(Sys, :sysimage_target) || return nothing
    # Ask a new process: loading packages overwrites this value in the current one
    return readchomp(`$(Base.julia_cmd()) --startup-file=no --history-file=no -e "print(Sys.sysimage_target())"`)
end

function expand_sysimage_target(cpu_target::AbstractString)
    (cpu_target == "sysimage" || startswith(cpu_target, "sysimage;")) || return String(cpu_target)
    target = default_cpu_target()
    target === nothing && return String(cpu_target)
    return target * chopprefix(cpu_target, "sysimage")
end

function is_cpu_target_directive(tok::AbstractString)
    name = (startswith(tok, '+') || startswith(tok, '-')) ? SubString(tok, 2) : tok
    return name in ("clone_all", "opt_size", "min_size") ||
           (startswith(name, "base(") && endswith(name, ")"))
end

function first_cpu_target(cpu_target::AbstractString)
    tokens = split(first(split(cpu_target, ';')), ',')
    return join([first(tokens); filter(!is_cpu_target_directive, tokens[2:end])], ',')
end

function validate_collect_hook(f)
    message = "the function passed as collect_hook must be a package function or a self-contained anonymous function; caller-defined Main types and names (including submodules) are unavailable"
    f isa Function || throw(ArgumentError("collect_hook must be a Function, got a value of type $(typeof(f))"))
    seen = Base.IdSet{Any}()
    serializer = Serialization.Serializer(IOBuffer())
    function visit(x)
        x in seen && return
        push!(seen, x)
        T = Base.unwrap_unionall(x isa Type ? x : typeof(x))
        T isa Union && foreach(visit, Base.uniontypes(T))
        if T isa DataType
            # Internal Serialization API: true for the Main anonymous functions it sends whole.
            Base.moduleroot(parentmodule(T)) === Main &&
                !Serialization.should_send_whole_type(serializer, T) && throw(ArgumentError(message))
            for p in T.parameters
                p isa Type && visit(p)
            end
        end
        (x isa Module || x isa Type || x isa AbstractString || isbitstype(typeof(x))) && return
        if x isa AbstractDict
            foreach(visit, keys(x))
            foreach(visit, values(x))
        elseif x isa Union{AbstractArray,AbstractSet,Tuple}
            isbitstype(eltype(x)) || foreach(visit, x)
        else
            for i in 1:fieldcount(typeof(x))
                isdefined(x, i) && visit(getfield(x, i))
            end
        end
    end
    visit(f)
    return nothing
end

function compile_products(recipe::ImageRecipe)
    if recipe.collect_hook !== nothing
        isdefined(Base.Compiler, :write_image!) || error("the function passed as collect_hook requires Julia 1.14+ (image emission API)")
        is_trim_enabled(recipe) || error("the function passed as collect_hook requires trimming; use trim_mode=\"safe\"")
        validate_collect_hook(recipe.collect_hook)
    end
    # Only strip IR / metadata if not `--trim=no`
    strip_args = String[]
    if is_trim_enabled(recipe)
        push!(strip_args, "--strip-ir")
        push!(strip_args, "--strip-metadata")
        # Julia versions that write the image at exit take `--trim` themselves
        if :trim in fieldnames(typeof(Base.JLOptions()))
            # On 1.12 prereleases, --trim requires --experimental; harmless on stable
            push!(strip_args, "--experimental")
            push!(strip_args, "--trim=$(recipe.trim_mode)")
        end
    end
    if recipe.output_type == "--output-bc"
        image_arg = "--output-bc"
    else
        image_arg = "--output-o"
    end
    # Default: export ccallable entrypoints for shared libraries
    if recipe.output_type == "--output-lib" && recipe.add_ccallables == false
        recipe.add_ccallables = true
    end
    # Default: disable signal handlers and limit to single thread for shared libraries
    if recipe.output_type == "--output-lib"
        get!(recipe.jl_options, "handle-signals", "no")
        get!(recipe.jl_options, "threads", "1")
    end
    if recipe.cpu_target === nothing
        recipe.cpu_target = get(default_cpu_target, ENV, "JULIA_CPU_TARGET")
    end
    if recipe.cpu_target !== nothing
        recipe.cpu_target = expand_sysimage_target(recipe.cpu_target)
    end
    # Ensure the app project is instantiated and precompiled
    if isdir(recipe.file)
        if recipe.project != ""
            error("Cannot separately specify a project when compiling a package")
        end
        recipe.project = recipe.file
    end

    project_arg = recipe.project == "" ? Base.active_project() : recipe.project

    # Always copy the project to a temp dir so Pkg.instantiate() can write Manifest.toml etc.
    # This avoids failures when the project dir is read-only (e.g. installed packages).
    # project_arg may be a Project.toml path (from Base.active_project()) or a directory.
    project_dir = isdir(project_arg) ? project_arg : dirname(project_arg)
    # Use the realpath so `Pkg.precompile` caches match (JuliaLang/julia#65405)
    tmp_project = realpath(mktempdir())
    for f in readdir(project_dir)
        src = joinpath(project_dir, f)
        dst = joinpath(tmp_project, f)
        cp(src, dst; force=true)
    end
    # Ensure copied files are writable — Pkg-installed packages are read-only,
    # and cp() preserves permissions. Pkg.instantiate() needs to write Manifest.toml etc.
    for (root, dirs, files) in walkdir(tmp_project)
        for name in Iterators.flatten((dirs, files))
            p = joinpath(root, name)
            chmod(p, filemode(p) | 0o200)
        end
    end
    project_arg = isdir(project_arg) ? tmp_project : joinpath(tmp_project, basename(project_arg))

    # Update any `[sources]` to refer to the original `project_dir`
    absolutize_paths!(tmp_project, project_dir)

    # Always clear JULIA_LOAD_PATH to prevent parent environment leakage
    # (e.g. when JuliaC is invoked as a Pkg app, the shim sets JULIA_LOAD_PATH
    # to JuliaC's own project, which would break user project compilation — #106/#124).
    # Pass the selected CPU target to every subprocess. An inherited
    # `JULIA_CPU_TARGET` must not override `recipe.cpu_target`.
    env_overrides = Dict{String,Any}("JULIA_LOAD_PATH" => nothing,
                                     "JULIA_CPU_TARGET" => recipe.cpu_target)

    if is_trim_enabled(recipe)
        # Inject the HostCPUFeatures `freeze_cpu_target` preference directly into the
        # temp project copy so it's visible without JULIA_LOAD_PATH manipulation.
        tmp_project_dir = isdir(project_arg) ? project_arg : dirname(project_arg)
        Preferences.set_preferences!(
            (Base.UUID("3e5b6fbb-0976-4d2c-9146-d79de83f2fb0"), "HostCPUFeatures"),
            "freeze_cpu_target" => true;
            project_toml = joinpath(tmp_project_dir, "Project.toml"),
            export_prefs = true,
            force = true,
        )
    end

    jit_target = recipe.cpu_target === nothing ? nothing : first_cpu_target(recipe.cpu_target)
    inst_cmd = addenv(`$(build_julia_cmd(cpu_target=jit_target)) --project=$project_arg -e "using Pkg; Pkg.instantiate(); Pkg.precompile()"`,
                      env_overrides...)
    recipe.verbose && println("Running: $inst_cmd")
    precompile_time = time_ns()
    if !run_with_suppressed_output(inst_cmd; quiet=recipe.quiet)
        error("Error encountered during instantiate/precompile of app project.")
    end
    # Record the instantiated project dir for future bundling steps, cleanup, etc.
    recipe.instantiated_project = tmp_project
    recipe.verbose && println("Precompilation took $((time_ns() - precompile_time)/1e9) s")
    # Compile the Julia code
    if recipe.img_path == ""
        tmpdir = mktempdir()
        recipe.img_path = joinpath(tmpdir, "image.o.a")
    end
    # Build command incrementally to guarantee proper token separation
    cmd = `$(build_julia_cmd(;cpu_target=recipe.cpu_target)) --startup-file=no --history-file=no`
    cmd = `$cmd --project=$project_arg $(image_arg) $(recipe.img_path) --output-incremental=no`
    for a in strip_args
        cmd = `$cmd $a`
    end
    for a in recipe.julia_args
        cmd = `$cmd $a`
    end
    cmd = `$cmd $(joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")) --scripts-dir $(JuliaC.SCRIPTS_DIR) --source $(abspath(recipe.file)) $(recipe.output_type)`
    if is_trim_enabled(recipe)
        cmd = `$cmd --trim=$(recipe.trim_mode)`
    end
    if recipe.add_ccallables
        cmd = `$cmd --compile-ccallable`
    end
    if recipe.use_loaded_libs
        cmd = `$cmd --use-loaded-libs`
    end
    if recipe.export_abi !== nothing
        cmd = `$cmd --export-abi $(recipe.export_abi)`
    end
    recipe.verbose && (cmd = `$cmd --verbose`)

    # Threading
    cmd = addenv(cmd, env_overrides...)
    recipe.verbose && println("Running: $cmd")
    # Show a spinner while the compiler runs (suppressed in quiet mode)
    (spinner_done, spinner_task) = if recipe.quiet
        (nothing, nothing)
    else
        _start_spinner("Compiling...")
    end
    compile_time = time_ns()
    try
        ok = if recipe.collect_hook === nothing
            run_with_suppressed_output(cmd; quiet=recipe.quiet)
        else
            # Use a file rather than stdin so the program keeps its stdin and load errors stay visible.
            mktemp() do path, io
                serialize(io, recipe.collect_hook)
                close(io)
                run_with_suppressed_output(`$cmd --collect-hook-file $path`; quiet=recipe.quiet)
            end
        end
        ok || error("Failed to compile $(recipe.file)")
    finally
        if spinner_task !== nothing
            spinner_done[] = true
            wait(spinner_task)
        end
    end
    recipe.verbose && println("Compilation took $((time_ns() - compile_time)/1e9) s")
    # Print compiled image size
    if recipe.verbose
        @assert isfile(recipe.img_path)
        img_sz = stat(recipe.img_path).size
        println("Image size: ", Base.format_bytes(img_sz))
    end
    # If C shim sources are provided, compile them to objects for linking stage
    for csrc in recipe.c_sources
        obj = replace(csrc, ".c" => ".o")
        cmdc = c_shim_compile_cmd(recipe, csrc, obj)
        recipe.verbose && println("Running: $cmdc")
        try
            run(cmdc)
        catch e
            error("C shim compilation failed: ", e)
        end
        push!(recipe.extra_objects, obj)
    end
    # Always compile the jl_options shim so that jl_parse_opts runs
    # consistently, even when no explicit options are provided.
    if !isempty(recipe.jl_options)
        _validate_jl_options(recipe.jl_options)
    end
    obj = _compile_jl_options_shim(recipe.jl_options; verbose=recipe.verbose)
    push!(recipe.extra_objects, obj)
end

const _SUPPORTED_JL_OPTIONS = Set([
    "handle-signals",
    "threads",
])

"""
Validate that all keys in `jl_options` are supported option names.
Option names match Julia CLI flags (e.g. `handle-signals`, `threads`).
"""
function _validate_jl_options(jl_options::Dict{String,String})
    for key in keys(jl_options)
        if key ∉ _SUPPORTED_JL_OPTIONS
            error("Unsupported jl_options key: \"$key\". Supported keys are: $(join(sort(collect(_SUPPORTED_JL_OPTIONS)), ", "))")
        end
    end
end

"""
Generate and compile a C shim that calls `jl_parse_opts` with a synthetic
argv in an `__attribute__((constructor))`.

The boilerplate C code lives in `scripts/juliac-jl-options-shim.c` and
`#include`s a generated `juliac-jl-options-body.h` containing the argv
string literals.

After compilation, links the shim into a trivial executable and runs it
to validate that `jl_parse_opts` accepts the options. This catches invalid
values at compile time rather than at load time.

Returns the path to the compiled object file.
"""
function _compile_jl_options_shim(jl_options::Dict{String,String}; verbose::Bool=false)
    compiler_cmd = JuliaC.get_compiler_cmd()
    default_cflags = JuliaC.JuliaConfig.cflags(; framework=false)
    tmpdir = mktempdir()
    shim_src = joinpath(JuliaC.SCRIPTS_DIR, "juliac-jl-options-shim.c")
    body_hdr = joinpath(tmpdir, "juliac-jl-options-body.h")
    init_obj = joinpath(tmpdir, "juliac-jl-options-init.o")
    # Generate argv entries for jl_parse_opts
    open(body_hdr, "w") do io
        println(io, "/* Generated by JuliaC — jl_parse_opts argv entries */")
        for (key, value) in jl_options
            println(io, "\"--$(key)=$(value)\",")
        end
    end
    verbose && println("Generated jl_options body: $body_hdr")
    # Compile the template shim with -I pointing at the generated body
    cmdc = compiler_cmd
    for cf in default_cflags
        cmdc = `$cmdc $cf`
    end
    cmdc = `$cmdc -I$tmpdir -c $shim_src -o $init_obj`
    verbose && println("Running: $cmdc")
    try
        run(cmdc)
    catch e
        error("jl_options init shim compilation failed: ", e)
    end
    # Validate by running julia with the same flags.
    if !isempty(jl_options)
        julia_bin = joinpath(Sys.BINDIR, "julia")
        validate_cmd = `$julia_bin --startup-file=no`
        for (key, value) in jl_options
            validate_cmd = `$validate_cmd --$(key)=$(value)`
        end
        validate_cmd = `$validate_cmd -e ""`
        verbose && println("Validating jl_options: $validate_cmd")
        errbuf = IOBuffer()
        if !success(pipeline(validate_cmd; stdout=devnull, stderr=errbuf))
            errmsg = String(take!(errbuf))
            error("Invalid --jl-option values: $(strip(errmsg))")
        end
    end
    return init_obj
end
