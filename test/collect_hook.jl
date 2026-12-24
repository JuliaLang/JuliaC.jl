@testset "Collection hooks" begin
    project = mktempdir()
    write(joinpath(project, "Project.toml"), """
        [deps]
        HookTools = "929c8272-3c58-4b5f-8c8e-27b696bc21b2"
        Markdown = "d6f4376e-aef5-505a-96c1-9c027394607a"
        [sources]
        HookTools = {path = $(repr(joinpath(@__DIR__, "HookTools")))}
        """)
    source = joinpath(project, "program.jl")
    img = ImageRecipe(file=source, project=project, output_type="--output-lib",
                      trim_mode="safe", cpu_target="native", quiet=true)
    failing = """
        __collect_hook__(code) = error("deliberate failure")
        Base.@ccallable one()::Cint = 1
        """
    if isdefined(Base.Compiler, :write_image!)
        write(source, """
            using HookTools
            using Markdown # its `__init__` is replaced by JuliaC's trim overrides after the hooks
            const __collect_hook__ = HookTools.__collect_hook__ # found twice, runs once per pass
            Base.@ccallable value()::Cstring = pointer(HookTools.value())
            """)
        log = joinpath(project, "passes.txt")
        withenv(() -> compile_products(img), "JULIAC_HOOK_LOG" => log)
        @test readlines(log) == ["1", "2"]
        @test occursin("SET_BY_THE_HOOK", read(img.img_path, String))

        for (program, message) in (failing => "failed: deliberate failure",
                                   "__collect_hook__(code) = true" => "after 4 passes")
            write(source, program)
            output = joinpath(project, "build.log")
            open(io -> redirect_stderr(() -> @test_throws(ErrorException, compile_products(img)), io), output, "w")
            reported = occursin("Collection hook from Main", read(output, String)) &&
                       occursin(message, read(output, String))
            @test reported
        end
    else # hooks are ignored before Julia 1.14
        write(source, failing)
        compile_products(img)
        @test isfile(img.img_path)
    end
    # and without trimming
    write(source, failing)
    buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
    @test success(`$(Base.julia_cmd()) --startup-file=no $buildscript --source $source --output-lib --trim=no`)
end
