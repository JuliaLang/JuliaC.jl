# Trimming tests ported from Base Julia test/trimming/

const TRIM_PROJ = abspath(joinpath(@__DIR__, "TrimmabilityProject"))

@testset "Trimming: executable size check" begin
    # Uses the existing TEST_SRC (test.jl) hello world
    # Verifies the executable size stays reasonable
    outdir = mktempdir()
    exeout = joinpath(outdir, "hello")

    img = JuliaC.ImageRecipe(
        file = TEST_SRC,
        output_type = "--output-exe",
        project = TEST_PROJ,
        trim_mode = "safe",
        # One CPU target, so this only measures trimming
        cpu_target = "native",
        quiet = true,
    )
    JuliaC.compile_products(img)
    link = JuliaC.LinkRecipe(image_recipe=img, outname=exeout)
    JuliaC.link_products(link)
    bun = JuliaC.BundleRecipe(link_recipe=link, output_dir=outdir)
    JuliaC.bundle_products(bun)

    actual_exe = Sys.iswindows() ? joinpath(outdir, "bin", basename(exeout) * ".exe") : joinpath(outdir, "bin", basename(exeout))
    @test isfile(actual_exe)

    # Test that the executable size stays reasonable (< 2.5MB for the executable itself)
    @test filesize(actual_exe) < 2_500_000
end

FINDS_USED_LIBRARIES && @testset "Trimming: libraries used $how are bundled" for (how, code, value) in (
        # LinearAlgebra's start-up code makes the same call, which must not count as a use.
        # `Libdl` and `library_names` are also names in JuliaC's script.
        ("by `ccall`", """
            using LinearAlgebra, Libdl
            library_names(x::AbstractString) = x
            use() = (BLAS.set_num_threads(1); BLAS.get_num_threads())
            """, "1"),
        ("by `dlopen`", """
            use() = Base.Libc.Libdl.dlopen("libopenblas$(Base.USE_BLAS64 ? "64_" : "")") != C_NULL
            """, "true"),
        ("by an unknown name", """
            name::String = "libopenblas$(Base.USE_BLAS64 ? "64_" : "")"
            use() = Base.Libc.Libdl.dlopen(name) != C_NULL
            """, "true"))
    outdir = mktempdir()
    src = joinpath(outdir, "used.jl")
    write(src, code, """
        function (@main)(args)
            println(Core.stdout, use())
            return 0
        end
        """)
    run_juliac_cli(["--output-exe", "used", "--trim=safe", "--project", TEST_PROJ,
                    "--bundle", outdir, "--quiet", src])
    @test any(startswith("libopenblas"), bundled_files(outdir))
    test_dependencies_bundled(outdir)
    @test readchomp(`$(joinpath(outdir, "bin", Sys.iswindows() ? "used.exe" : "used"))`) == value
end

if JuliaC._JULIA_DECLARES_RUNTIME_LIBRARIES
    @testset "Standard library JLLs that packages depend on" begin
        function jlls(deps...)
            project = mktempdir()
            uuids = Dict(pkg.name => pkg.uuid for pkg in keys(Base.loaded_modules) if pkg.uuid !== nothing)
            write(joinpath(project, "Project.toml"), "[deps]\n",
                  ("$dep = \"$(uuids[dep])\"\n" for dep in deps)...)
            run(`$(Base.julia_cmd()) --project=$project -e "using Pkg; Pkg.instantiate()"`)
            return JuliaC.jll_dependencies(JuliaC.PackageCompiler.create_pkg_context(project))
        end
        @test isempty(jlls("LinearAlgebra"))
        @test issubset(["OpenBLAS_jll", "CompilerSupportLibraries_jll"], jlls("libblastrampoline_jll"))
    end
end

@testset "Trimming: trimmability.jl (various constructs)" begin
    outdir = mktempdir()
    exeout = joinpath(outdir, "trimmability")

    # Build trimmability project as executable - tests OncePerProcess, Sockets, sort, map, etc.
    img = JuliaC.ImageRecipe(
        file = TRIM_PROJ,
        output_type = "--output-exe",
        trim_mode = "safe",
        quiet = true,
    )
    JuliaC.compile_products(img)
    link = JuliaC.LinkRecipe(image_recipe=img, outname=exeout)
    JuliaC.link_products(link)
    bun = JuliaC.BundleRecipe(link_recipe=link, output_dir=outdir)
    JuliaC.bundle_products(bun)

    actual_exe = Sys.iswindows() ? joinpath(outdir, "bin", basename(exeout) * ".exe") : joinpath(outdir, "bin", basename(exeout))
    @test isfile(actual_exe)

    # Test output - the program should output:
    # 1. "Hello, world!" (from OncePerProcess)
    # 2. PROGRAM_FILE (the path to the executable)
    # 3. arg1
    # 4. arg2
    # 5. The sum_areas result: 4.0 + pi = 7.141592653589793
    # 6. _test_cat() result (a Float64)
    # 7. nested reductions with `init` inside a generator reduction
    # 8. regular expressions
    output = readchomp(`$actual_exe arg1 arg2`)
    lines = split(output, '\n')
    @test length(lines) >= 8
    @test lines[1] == "Hello, world!"
    @test lines[2] == actual_exe  # PROGRAM_FILE
    @test lines[3] == "arg1"
    @test lines[4] == "arg2"
    @test parse(Float64, lines[5]) ≈ (4.0 + pi)
    @test parse(Float64, lines[6]) isa Float64
    @test lines[7] == "nested reductions: 2 9.0"
    @test lines[8] == "regex: julia a#b#c# 4 true"
end

@testset "Trimming: libsimple.jl C application test" begin
    outdir = mktempdir()
    libout = joinpath(outdir, "libsimple")

    # Build the libsimple library
    img = JuliaC.ImageRecipe(
        file = joinpath(@__DIR__, "libsimple.jl"),
        output_type = "--output-lib",
        project = TEST_LIB_PROJ,
        add_ccallables = true,
        trim_mode = "safe",
        quiet = true,
    )
    JuliaC.compile_products(img)
    link = JuliaC.LinkRecipe(image_recipe=img, outname=libout)
    JuliaC.link_products(link)
    bun = JuliaC.BundleRecipe(link_recipe=link, output_dir=outdir)
    JuliaC.bundle_products(bun)

    # Library location differs by platform: bin/ on Windows, lib/ on Unix
    libdir = joinpath(outdir, Sys.iswindows() ? "bin" : "lib")
    libpath = joinpath(libdir, basename(libout) * "." * Base.BinaryPlatforms.platform_dlext())
    @test isfile(libpath)

    # Compile and run the C application that uses libsimple
    # Use JuliaC's compiler (MinGW on Windows, system compiler on Unix)
    bindir = joinpath(outdir, "bin")
    mkpath(bindir)
    csrc = abspath(joinpath(@__DIR__, "c", "capplication.c"))
    exe = joinpath(bindir, Sys.iswindows() ? "capplication.exe" : "capplication")
    cc = JuliaC.get_compiler_cmd()

    if Sys.islinux()
        run(`$cc $(cflags()) -o $exe $csrc -ldl`)
    else
        run(`$cc $(cflags()) -o $exe $csrc`)
    end

    # Run the C application
    output = readlines(`$exe $libpath`)
    @test length(output) == 2
    @test output[1] == "Sum of copied values: 6.000000"
    @test output[2] == "Count of same vectors: 1"
end
