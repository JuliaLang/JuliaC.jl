@testset "Build hooks" begin
    project = realpath(mktempdir())
    mkdir(joinpath(project, "src"))
    write(joinpath(project, "Project.toml"), """
        name = "HookProgram"
        uuid = "5e0d1f7c-93f5-4b1f-8f0e-3b8f3c0c7a55"
        version = "0.1.0"
        [deps]
        HookTools = "929c8272-3c58-4b5f-8c8e-27b696bc21b2"
        Markdown = "d6f4376e-aef5-505a-96c1-9c027394607a"
        [sources]
        HookTools = {path = $(repr(joinpath(@__DIR__, "HookTools")))}
        """)
    main = """
        function (@main)(args::Vector{String})
            println(Core.stdout, HookTools.value())
            println(Core.stdout, HookTools.extension_value(Markdown.MD()))
            println(Core.stdout, HookTools.value_at_exit())
            println(Core.stdout, Base.invokelatest(HookTools.hidden_by_invokelatest)::String)
            return 0
        end
        """
    # importing a hook doesn't call it twice, and an imported flag belongs to the other package
    write(joinpath(project, "src", "HookProgram.jl"), """
        module HookProgram
        using HookTools, Markdown
        import HookTools: __juliac_trim__, __juliac_finalize__
        $main
        end
        """)
    # hooks of a script are ignored
    script = joinpath(project, "program.jl")
    write(script, """
        using HookTools, Markdown
        HookTools.setup()
        $main
        __juliac_trim__() = error("called")
        __juliac_finalize__(code, ctx) = error("called")
        """)

    # returns the calls of hooks, and the output if the build failed
    log = joinpath(project, "calls.txt")
    function build(mode, file; trim_mode="safe")
        rm(log; force=true)
        img = ImageRecipe(; file, output_type="--output-exe", trim_mode,
                          cpu_target="native", quiet=true,
                          (isdir(file) ? (;) : (; project))...)
        output = joinpath(project, "build.log")
        failed = withenv("JULIAC_HOOK_LOG" => log, "JULIAC_HOOK_MODE" => mode) do
            open(io -> redirect_stderr(io) do
                try
                    compile_products(img)
                    false
                catch
                    true
                end
            end, output, "w")
        end
        calls = isfile(log) ? readlines(log) : String[]
        return img, calls, failed ? read(output, String) : nothing
    end

    if isdefined(Base, :Compiler) && isdefined(Base.Compiler, :write_image!)
        for (file, mod, trim_mode) in ((project, "HookProgram", "safe"),
                                       (script, "Main", "unsafe"))
            img, calls, failure = build("", file; trim_mode)
            @test failure === nothing
            # every hook is called once
            @test sort(calls) == ["HookTools $mod $file", "HookToolsMarkdownExt $mod $file"]
            link = LinkRecipe(image_recipe=img, outname=joinpath(project, "program"))
            link_products(link)
            bundle = joinpath(project, "bundle$mod")
            bundle_products(BundleRecipe(link_recipe=link, output_dir=bundle))
            exe = joinpath(bundle, "bin", Sys.iswindows() ? "program.exe" : "program")
            @test readlines(`$exe`) == ["trimmed", "trimmed", "not set at exit",
                                        "FILLED_IN: not trimmed $(pwd())"]
            # the program doesn't contain the environment that hooks can start processes with
            contents = read(exe, String)
            @test contains(contents, "FILLED_IN: ")
            @test !contains(contents, "JULIAC_HOOK_LOG=")
        end

        # errors have a backtrace
        for trim_mode in ("safe", "unsafe")
            _, _, failure = build("finalize_error", script; trim_mode)
            @test contains(failure, "`__juliac_finalize__` hook from HookTools failed")
            @test contains(failure, "deliberate failure")
            @test contains(failure, "HookTools.jl:")
        end

        # hooks know if something changed the program once it has been loaded
        for mode in ("atexit", "finalizer", "atexit_finalizer", "atexit_entrypoint")
            _, calls, failure = build(mode, script)
            @test failure === nothing
            @test sort(calls) == ["HookTools Main $script modified",
                                  "HookToolsMarkdownExt Main $script modified"]
        end
        # and can't do so themselves
        for mode in ("finalize_method", "finalize_entrypoint")
            _, _, failure = build(mode, script)
            @test contains(failure, "`__juliac_finalize__` hook from HookTools changed the program")
        end
        _, _, failure = build("finalize_task", script)
        @test contains(failure, "a task started by a `__juliac_finalize__` hook changed the program")
    else # hooks are ignored before Julia 1.14
        img, calls, failure = build("finalize_error", script)
        @test failure === nothing
        @test isempty(calls)
        link = LinkRecipe(image_recipe=img, outname=joinpath(project, "program"))
        link_products(link)
        bundle = joinpath(project, "bundle")
        bundle_products(BundleRecipe(link_recipe=link, output_dir=bundle))
        exe = joinpath(bundle, "bin", Sys.iswindows() ? "program.exe" : "program")
        @test readlines(`$exe`)[1:2] == ["not trimmed", "not trimmed"]
    end

    # inference knows the value of the flag in a regular session
    load_path = join([@__DIR__, "@stdlib"], Sys.iswindows() ? ';' : ':')
    cmd = `$(Base.julia_cmd()) --startup-file=no -e "using HookTools
        print(only(Base.return_types(() -> Val(HookTools.__juliac_trim__()), ())))"`
    @test read(addenv(cmd, "JULIA_LOAD_PATH" => load_path), String) == "Val{false}"

    # hooks are also ignored without trimming. (this doesn't write any output, as compiling
    # everything is slow)
    rm(log; force=true)
    buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
    check = joinpath(project, "check.jl")
    write(check, """
        include($(repr(script)))
        # called instead of writing the image, once the build script is done
        atexit(() -> HookTools.value() == "not trimmed" || exit(1))
        """)
    cmd = `$(Base.julia_cmd()) --startup-file=no $buildscript --source $check --output-lib --trim=no`
    @test success(addenv(cmd, "JULIA_LOAD_PATH" => load_path, "JULIAC_HOOK_LOG" => log,
                         "JULIAC_HOOK_MODE" => "finalize_error"))
    @test !isfile(log)
end
