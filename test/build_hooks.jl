@testset "Build hooks" begin
    project = mktempdir()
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
            println(Core.stdout, HookTools.value_at_exit())
            println(Core.stdout, Base.invokelatest(HookTools.hidden_by_invokelatest)::String)
            return 0
        end
        """
    # Markdown loads the extension, which also has hooks. Importing a hook doesn't call it twice.
    write(joinpath(project, "src", "HookProgram.jl"), """
        module HookProgram
        using HookTools, Markdown
        import HookTools: __juliac_prepare__, __juliac_finalize__
        $main
        end
        """)
    # hooks of a script are ignored
    script = joinpath(project, "program.jl")
    write(script, """
        using HookTools, Markdown
        $main
        __juliac_prepare__(usermod) = error("called")
        __juliac_finalize__(code, usermod) = error("called")
        """)
    # the hook loads Markdown, and thus the extension
    late_script = joinpath(project, "late.jl")
    write(late_script, "using HookTools\n$main")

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
        for (file, usermod, mode, trim_mode) in ((project, "HookProgram", "", "safe"),
                                                 (script, "Main", "", "unsafe"),
                                                 (late_script, "Main", "late_load", "safe"))
            img, calls, failure = build(mode, file; trim_mode)
            @test failure === nothing
            # every hook is called once, and all of them prepare before any finalizes
            @test sort(calls[1:2]) == ["HookTools:prepare $usermod",
                                       "HookToolsMarkdownExt:prepare $usermod"]
            @test sort(calls[3:end]) == ["HookTools:finalize $usermod",
                                         "HookToolsMarkdownExt:finalize $usermod"]
            link = LinkRecipe(image_recipe=img, outname=joinpath(project, "program"))
            link_products(link)
            bundle = joinpath(project, "bundle$mode$usermod")
            bundle_products(BundleRecipe(link_recipe=link, output_dir=bundle))
            exe = joinpath(bundle, "bin", Sys.iswindows() ? "program.exe" : "program")
            @test readlines(`$exe`) == ["SET_BY_THE_HOOK", "not set at exit", "FILLED_IN"]
        end

        # a hook can also add entry points (it checks that they are collected)
        _, _, failure = build("entrypoint", script)
        @test failure === nothing

        # errors have a backtrace
        for (mode, hook, trim_mode) in (("prepare_error", "__juliac_prepare__", "safe"),
                                        ("finalize_error", "__juliac_finalize__", "safe"),
                                        ("finalize_error", "__juliac_finalize__", "unsafe"))
            _, _, failure = build(mode, script; trim_mode)
            @test contains(failure, "`$hook` hook from HookTools failed")
            @test contains(failure, "deliberate failure")
            @test contains(failure, "HookTools.jl:")
        end

        # only one hook can change the program, and only when preparing
        for (mode, file) in (("conflict", script), ("late_conflict", late_script))
            _, _, failure = build(mode, file)
            @test contains(failure, r"hooks from both HookTools\w* and HookTools\w* changed the program")
        end
        for mode in ("atexit", "finalizer", "prepare_finalizer", "atexit_finalizer")
            _, calls, failure = build(mode, script)
            @test contains(failure, "`atexit` hooks or finalizers changed the program")
            @test !any(contains("finalize "), calls)
        end
        for mode in ("finalize_method", "finalize_entrypoint")
            _, _, failure = build(mode, script)
            @test contains(failure, "`__juliac_finalize__` hook from HookTools changed the program")
        end
        _, _, failure = build("finalize_task", script)
        @test contains(failure, "a task started by a `__juliac_finalize__` hook changed the program")
    else # hooks are ignored before Julia 1.14
        _, calls, failure = build("prepare_error", script)
        @test failure === nothing
        @test isempty(calls)
    end

    # and without trimming. (this doesn't write any output, as compiling everything is slow)
    rm(log; force=true)
    buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
    cmd = `$(Base.julia_cmd()) --startup-file=no $buildscript --source $script --output-lib --trim=no`
    load_path = join([@__DIR__, "@stdlib"], Sys.iswindows() ? ';' : ':')
    @test success(addenv(cmd, "JULIA_LOAD_PATH" => load_path, "JULIAC_HOOK_LOG" => log,
                         "JULIAC_HOOK_MODE" => "prepare_error"))
    @test !isfile(log)
end
