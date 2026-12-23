named_main_hook(code) = false
struct MainCapture
    value::Int
end
struct CallableHook end
(::CallableHook)(code) = false
module HookCaller
    named(code) = false
    anonymous() = code -> false
    struct Capture
        value::Int
    end
end

@testset "Experimental collection hooks" begin
    if !isdefined(Base.Compiler, :write_image!)
        @test_throws r"collect_hook requires Julia 1.14" compile_products(ImageRecipe(collect_hook=code -> false))
        @test_skip false
    else
        include(joinpath(@__DIR__, "..", "examples", "collect_hook", "build.jl"))
        mktempdir() do dir
            project = joinpath(dir, "project")
            cp(joinpath(@__DIR__, "..", "examples", "collect_hook"), project)
            tools = joinpath(@__DIR__, "collect_hook_packages", "HookTools")
            write(joinpath(project, "Project.toml"), """
                [deps]
                PrebuiltDemo = "a173c13c-62c7-438c-a599-a3d98b8c8111"
                HookTools = "929c8272-3c58-4b5f-8c8e-27b696bc21b2"
                Mmap = "a63ad114-7e13-5084-954f-fe012c677804"
                [sources]
                PrebuiltDemo = {path = "PrebuiltDemo"}
                HookTools = {path = $(repr(tools))}
                """)
            source = joinpath(project, "library.jl")
            open(source, "a") do io
                write(io, """
                    using HookTools, Mmap
                    verbose() = :user # The build script must not take these names.
                    collect_hook() = :user
                    report_hooks() = :user
                    hook_only_helper() = "HOOK_ONLY_PAYLOAD_should_be_trimmed"
                    const program_passes = Ref(0)
                    function __collect_hook__(code)
                        @assert !isempty(hook_only_helper())
                        program_passes[] += 1
                        @assert HookTools.passes[] == program_passes[]
                        @assert Base.get_extension(HookTools, :HookToolsExt).passes[] == program_passes[]
                        @assert all(ci -> !(ci isa Core.CodeInstance) || ci.def.def.name ∉ (:__collect_hook__, :hook_only_helper, :named_hook, :alias_hook), code.codeinfos)
                        false
                    end
                    module AliasHook
                        import ..HookTools
                        const __collect_hook__ = HookTools.alias_hook
                    end
                    module DuplicateHook # The pass assertions above fail if this runs HookTools' hook again.
                        import ..HookTools
                        const __collect_hook__ = HookTools.__collect_hook__
                    end
                    read(stdin, String) # Programs may consume stdin before hooks are loaded.
                    module ImportOnly
                        import HookTools: __collect_hook__
                    end
                    # A superseded C method must not make a no-op hook fail.
                    Base.@ccallable cube_code()::Cstring = pointer(PrebuiltDemo.prebuilt(PrebuiltDemo.cube, Tuple{Int}))
                    """)
            end
            captured = Dict(:calls => 0)
            seen = Set{Int}()
            path = joinpath(dir, "passes.txt")
            img = ImageRecipe(file=source, project=project, output_type="--output-lib",
                              trim_mode="safe", cpu_target="native", quiet=true)
            img.collect_hook = let captured=captured, seen=seen, path=path
                code -> begin
                    pass = getglobal(Main, :program_passes)[]
                    @assert pass == length(seen) + 1
                    @assert captured[:calls] == length(seen)
                    @assert getglobal(Main, :HookTools).alias_passes[] == pass
                    push!(seen, pass)
                    captured[:calls] += 1
                    open(io -> println(io, pass), path, "a")
                    pass == 1
                end
            end
            img.quiet = false
            img.verbose = true
            logfile = joinpath(dir, "verbose.log")
            # Returns f's result and whether the hook payload file was removed from a private
            # temporary directory (JuliaC's scratch directories are removed at process exit).
            function with_private_tempdir(f)
                tmp = mktempdir()
                result = withenv(f, "TMPDIR" => tmp, "TEMP" => tmp, "TMP" => tmp)
                return result, !any(isfile, readdir(tmp; join=true))
            end
            lib, payload_removed = with_private_tempdir() do
                open(logfile, "w") do io
                    redirect_stdout(io) do
                        build_example(joinpath(dir, "combined"), img)
                    end
                end
            end
            @test payload_removed
            output = read(logfile, String)
            # Verbose output includes the environment, so test only Booleans to keep it out of failure messages.
            for label in ("PrebuiltDemo", "HookTools", "HookToolsExt", "Main", "Main.AliasHook", "the function passed as collect_hook")
                found = occursin("Collection hook: $label", output)
                @test found
            end
            for label in ("Main.ImportOnly", "Main.DuplicateHook")
                listed = occursin("Collection hook: $label", output)
                @test !listed
            end
            img.quiet = true
            img.verbose = false
            @test readlines(path) == ["1", "2"]
            @test isempty(seen) && captured[:calls] == 0
            @test !occursin(path, read(lib, String))
            image = read(lib, String)
            @test !occursin("HOOK_ONLY_PAYLOAD_should_be_trimmed", image)
            @test occursin("End function", image)

            # Serialization resolves a named package function against the program's loaded package.
            pushfirst!(LOAD_PATH, dirname(tools))
            try
                toolsmod = Base.require(Main, :HookTools)
                @test toolsmod.passes[] == 0
                # The program also finds the same function, which must still run only once.
                write(source, """
                    using HookTools, Mmap
                    module NamedAlias
                        import HookTools
                        const __collect_hook__ = HookTools.named_hook
                    end
                    Base.@ccallable named_value()::Cint = 42
                    """)
                img.collect_hook = toolsmod.named_hook
                evidence = joinpath(dir, "named.txt")
                withenv("JULIAC_HOOK_TEST_FILE" => evidence) do
                    compile_products(img)
                end
                @test readlines(evidence) == ["named package hook"]
                @test toolsmod.passes[] == 0
            finally
                popfirst!(LOAD_PATH)
            end
            # JuliaC's trim overrides replace Markdown's `__init__` after the hook passes. The
            # final collection must not compile the original, which fails trim verification.
            # An entry point that the hook adds itself must stay, even for an `__init__` method.
            write(source, """
                using Markdown
                module HookInit
                    __init__() = nothing
                    __init__(x::Int) = ccall(:puts, Cint, (Cstring,), "HOOK_ADDED_ENTRY_PAYLOAD")
                end
                function __collect_hook__(code)
                    Base.Experimental.entrypoint(HookInit.__init__, (Int,))
                    false
                end
                Base.@ccallable markdown_value()::Cint = 1
                """)
            img.collect_hook = nothing
            built = try
                compile_products(img)
                true
            catch
                false
            end
            @test built
            @test built && occursin("HOOK_ADDED_ENTRY_PAYLOAD", read(img.img_path, String))
            img.collect_hook = code -> false
            img.trim_mode = "no"
            @test_throws r"collect_hook requires trimming" compile_products(img)
            img.trim_mode = "safe"
            for bad in (CallableHook(), "Tools.hook")
                img.collect_hook = bad
                @test_throws r"collect_hook must be a Function" compile_products(img)
            end
            for bad in (named_main_hook, HookCaller.named,
                        HookCaller.anonymous(), let x=MainCapture(1); code -> x end,
                        let x=Dict(:value => HookCaller.Capture(1)); code -> x end,
                        let x=MainCapture[]; code -> x end,
                        let x=MainCapture; code -> x end,
                        let x=Union{Int,MainCapture}; code -> x end)
                img.collect_hook = bad
                @test_throws r"the function passed as collect_hook.*Main" compile_products(img)
            end
            # Large captures must not mask a failure before the program reads its hook.
            write(source, "error(\"program load failure before hook\")")
            img.collect_hook = let bytes=fill(UInt8(1), 8 * 1024^2); code -> isempty(bytes) end
            load_log = joinpath(dir, "load-error.log")
            err, payload_removed = with_private_tempdir() do
                open(load_log, "w") do io
                    redirect_stderr(io) do
                        try
                            compile_products(img)
                        catch e
                            e
                        end
                    end
                end
            end
            @test err isa ErrorException
            own_error = occursin("program load failure before hook", read(load_log, String))
            @test own_error
            @test payload_removed

            buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
            write(source, "Base.@ccallable hook_value()::Cint = 1")
            payload = joinpath(dir, "unsupported.bin")
            JuliaC.serialize(payload, let x=HookCaller.Capture(1); code -> x end)
            log = IOBuffer()
            cmd = `$(Base.julia_cmd()) --startup-file=no --output-o=$(joinpath(dir, "bad.o")) --output-incremental=no $buildscript --source $source --output-lib --compile-ccallable --trim=safe --collect-hook-file $payload`
            @test !success(pipeline(cmd; stdout=log, stderr=log))
            output = String(take!(log))
            described = occursin("The function passed as collect_hook could not be deserialized", output) && occursin("Main names and types", output)
            misleading = occursin("load its package in the program", output)
            @test described && !misleading

            for (body, message) in (
                ("Core.eval(Main, :(module HookOnly; __init__() = nothing; end)); false", "HookOnly"),
                ("Core.eval(Module(), :(module InAnon; __init__() = nothing; end)); false", "InAnon"),
                ("Core.eval(Main, :(hook_value()::Cint = 7)); false", "replaced an @ccallable method"),
                ("true", "after 4 passes"),
                ("error(\"deliberate failure\")", "deliberate failure"),
                ("1", "Bool"),
            )
                write(source, """
                    Base.@ccallable hook_value()::Cint = 1
                    Base.@ccallable hook_value()::Cint = 2
                    module RuleOwner
                        __collect_hook__(code) = begin; $body; end
                    end
                    """)
                log = IOBuffer()
                cmd = `$(Base.julia_cmd()) --startup-file=no --output-o=$(joinpath(dir, "bad.o")) --output-incremental=no $buildscript --source $source --output-lib --compile-ccallable --trim=safe`
                @test !success(pipeline(cmd; stdout=log, stderr=log))
                output = String(take!(log))
                @test occursin(message, output)
                @test occursin("Collection hook from Main.RuleOwner", output)
            end
            write(source, "module BadHook; __collect_hook__ = 1; end")
            log = IOBuffer()
            cmd = `$(Base.julia_cmd()) --startup-file=no $buildscript --source $source --output-lib`
            @test success(pipeline(`$cmd --trim=no`; stdout=log, stderr=log))
            @test !success(pipeline(`$cmd --trim=safe`; stdout=log, stderr=log))
            @test occursin("Collection hook from Main.BadHook must be a function", String(take!(log)))

            # Without a hook, discovery must not invoke the collector even once.
            write(source, """
                @eval Base.Compiler collect_and_infer_code(worlds::Vector{UInt}; trim=false, compile_all=false) = error("unexpected collection")
                module ImportedOnly; import Base: wait as __collect_hook__; end
                module Unbound; global __collect_hook__; end
                module Deprecated; Base.@deprecate_binding __collect_hook__ nothing; end
                """)
            log = IOBuffer()
            # Stop before the trim overrides: only discovery should execute in this probe.
            probe = "include_string(Main, first(split(read(ARGS[1], String), \"\\n# Run the verifier\"; limit=2)), ARGS[1])"
            probe_cmd = `$(Base.julia_cmd()) --startup-file=no -e $probe $buildscript --source $source --output-lib --trim=safe --verbose`
            ok = success(pipeline(probe_cmd; stdout=log, stderr=log))
            @test ok
            any_hook = occursin("Collection hook:", String(take!(log)))
            @test !any_hook
        end
    end
end
