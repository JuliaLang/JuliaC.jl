named_main_hook(code) = false

@testset "Experimental collection hooks" begin
    if !isdefined(Base.Compiler, :write_image!)
        @test_throws r"collect_hook requires Julia 1.14" compile_products(ImageRecipe(collect_hook=code -> false))
        @test_skip false
    else
        include(joinpath(@__DIR__, "..", "examples", "collect_hook", "build.jl"))
        mktempdir() do dir
            # This is the worked example itself, not a second implementation of its flow.
            lib = build_example(joinpath(dir, "automatic"))
            @test !occursin("HOOK_ONLY_PAYLOAD_should_be_trimmed", read(lib, String))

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
                    verbose() = :user
                    const program_passes = Ref(0)
                    function __collect_hook__(code)
                        program_passes[] += 1
                        @assert HookTools.passes[] == program_passes[]
                        @assert Base.get_extension(HookTools, :HookToolsExt).passes[] == program_passes[]
                        @assert all(ci -> !(ci isa Core.CodeInstance) || ci.def.def.name ∉ (:__collect_hook__, :hook_only_helper, :named_hook), code.codeinfos)
                        false
                    end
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
                    push!(seen, pass)
                    captured[:calls] += 1
                    open(io -> println(io, pass), path, "a")
                    pass == 1
                end
            end
            img.quiet = false
            img.verbose = true
            logfile = joinpath(dir, "verbose.log")
            lib = open(logfile, "w") do io
                redirect_stdout(io) do
                    build_example(joinpath(dir, "combined"), img)
                end
            end
            output = read(logfile, String)
            for label in ("PrebuiltDemo", "HookTools", "HookToolsExt", "Main")
                @test occursin("Collection hook: $label", output)
            end
            @test !occursin("Collection hook: Main.ImportOnly", output)
            img.quiet = true
            img.verbose = false
            @test readlines(path) == ["1", "2"]
            @test isempty(seen) && captured[:calls] == 0
            @test !occursin(path, read(lib, String))
            @test !occursin("HOOK_ONLY_PAYLOAD_should_be_trimmed", read(lib, String))

            # Serialization resolves a named package function against the program's loaded package.
            pushfirst!(LOAD_PATH, dirname(tools))
            try
                toolsmod = Base.require(Main, :HookTools)
                @test toolsmod.passes[] == 0
                # Reuse the driver with simple exports; shipping a named function needs no
                # second round of marker compilation, and its effect must be observable.
                write(source, """
                    using HookTools, Mmap
                    Base.@ccallable square_code()::Cstring = pointer(HookTools.named_data())
                    Base.@ccallable cube_code()::Cstring = pointer(HookTools.named_data())
                    """)
                img.collect_hook = toolsmod.named_hook
                build_example(joinpath(dir, "named"), img)
                @test toolsmod.passes[] == 0 && Base.invokelatest(toolsmod.named_data) == ""
            finally
                popfirst!(LOAD_PATH)
            end
            img.collect_hook = code -> false
            img.trim_mode = "no"
            @test_throws r"collect_hook requires trimming" compile_products(img)
            @test_throws MethodError ImageRecipe(collect_hook="Tools.hook")
            img.trim_mode = "safe"
            img.collect_hook = named_main_hook
            @test_throws r"anonymous function or put it in a package" compile_products(img)

            buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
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
            @test success(pipeline(probe_cmd; stdout=log, stderr=log))
            @test !occursin("Collection hook:", String(take!(log)))
        end
    end
end
