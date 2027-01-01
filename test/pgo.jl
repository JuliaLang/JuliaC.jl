const TEST_PGO_PROJ = abspath(joinpath(@__DIR__, "PGOProject"))

@testset "PGO command" begin
    parse_args(args...) = JuliaC._parse_cli_args(["--output-exe", "app", args..., TEST_PROJ])[1]
    @test parse_args().pgo_train === nothing
    for args in (("--pgo", "test -n {}"), ("--pgo=test -n {}",))
        train = parse_args(args...).pgo_train
        @test train("program")
        @test_throws "training command failed" train("")
    end
    @test_throws "--pgo requires a command" JuliaC._parse_cli_args(["--output-exe", "app", TEST_PROJ, "--pgo"])
    @test_throws "runs the program as `{}`" parse_args("--pgo", "./train.sh")
end

if Sys.WORD_SIZE == 64
@testset "PGO" begin
    @eval module PGOReference
        include($(joinpath(TEST_PGO_PROJ, "src", "PGOProject.jl")))
    end
    expected = join(Base.invokelatest(PGOReference.PGOProject.run, 500), " ")

    @testset "executable" begin
        outdir = mktempdir()
        args = ["--output-exe", "pgo", "--bundle", outdir, "--trim=safe", "--experimental", "--quiet",
                "--pgo", "{} 500", TEST_PGO_PROJ]
        cd(() -> JuliaC._main_cli(args), outdir)
        @test readchomp(`$(joinpath(outdir, "bin", Sys.iswindows() ? "pgo.exe" : "pgo")) 500`) == expected
    end

    @testset "library" begin
        ctest = joinpath(mktempdir(), Sys.iswindows() ? "ctest.exe" : "ctest")
        libdl = Sys.islinux() ? `-ldl` : ``
        run(`$(JuliaC.get_compiler_cmd()) $(cflags()) -o $ctest $(joinpath(@__DIR__, "c", "ctest.c")) $libdl`)
        trained = String[]
        function train(lib)
            push!(trained, lib)
            # The linker ignores this flag on Windows
            Sys.iswindows() || @test contains(read(lib, String), "/pgo_ld_flags")
            run(`$ctest $lib`)
        end
        img = ImageRecipe(; file=TEST_PGO_PROJ, output_type="--output-lib", trim_mode="safe",
                          quiet=true, pgo_train=train, pgo_ld_flags=["-Wl,-rpath,/pgo_ld_flags"])
        compile_products(img)
        @test length(trained) == 1
        @test !ispath(dirname(only(trained)))
        link = LinkRecipe(image_recipe=img, outname=joinpath(mktempdir(), "libpgo"))
        link_products(link)
        env = Sys.iswindows() ? ("PATH" => string(Sys.BINDIR, ";", ENV["PATH"]),) : ()
        withenv(env...) do
            @test success(pipeline(`$ctest $(link.outname)`; stderr))
        end
    end

    @testset "errors" begin
        recipe(; kwargs...) = ImageRecipe(; file=TEST_PGO_PROJ, output_type="--output-exe",
                                          trim_mode="safe", quiet=true, kwargs...)
        @test_throws "wrote no profile" compile_products(recipe(pgo_train = Returns(nothing)))
        @test_throws "can't be used with --output-o" compile_products(recipe(output_type="--output-o", pgo_train=identity))
    end
end
end
