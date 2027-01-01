# The Libdl overrides of `use_loaded_libs` (src/scripts/juliac-libdl-overrides.jl)
@testset "Libdl overrides (use_loaded_libs)" begin
    script = joinpath(JuliaC.SCRIPTS_DIR, "juliac-libdl-overrides.jl")

    @testset "in a session" begin
        # in a separate process, as the script replaces `Libdl.dlopen`
        session = joinpath(@__DIR__, "libdl_overrides_session.jl")
        @test success(run(`$(Base.julia_cmd()) --startup-file=no --history-file=no $session $script`))
    end

    @testset "trimmed library" begin
        outdir = mktempdir()
        libout = joinpath(outdir, "libloadedlibs")
        img = JuliaC.ImageRecipe(
            file = joinpath(@__DIR__, "lib_loaded_libs.jl"),
            output_type = "--output-lib",
            project = TEST_LIB_PROJ,
            add_ccallables = true,
            trim_mode = "safe",
            use_loaded_libs = true,
            quiet = true,
        )
        # storing `dlopen(path)` into a `Ptr{Cvoid}` field passes the trim verifier
        JuliaC.compile_products(img)
        link = JuliaC.LinkRecipe(image_recipe=img, outname=libout, rpath=JuliaC.RPATH_BUNDLE)
        JuliaC.link_products(link)
        JuliaC.bundle_products(JuliaC.BundleRecipe(link_recipe=link, output_dir=outdir))
        libpath = joinpath(outdir, Sys.iswindows() ? "bin" : "lib",
                           basename(libout) * "." * Base.BinaryPlatforms.platform_dlext())
        @test isfile(libpath)

        csrc = abspath(joinpath(@__DIR__, "c", "ctest_loaded_libs.c"))
        bindir = joinpath(outdir, "bin")
        mkpath(bindir)
        exe = joinpath(bindir, Sys.iswindows() ? "ctest_loaded_libs.exe" : "ctest_loaded_libs")
        cc = JuliaC.get_compiler_cmd()
        if Sys.islinux()
            run(`$cc $(cflags()) -o $exe $csrc -ldl`)
        elseif Sys.iswindows()
            run(`$cc $(cflags()) -municode -o $exe $csrc`)
        else
            run(`$cc $(cflags()) -o $exe $csrc`)
        end

        # opening a library by its absolute path before PCRE is loaded used to hang
        out = Pipe()
        proc = run(pipeline(`$exe $libpath`; stdout=out); wait=false)
        close(out.in)
        output = @async read(out, String)
        finished = timedwait(() -> process_exited(proc), 120) === :ok
        finished || kill(proc)
        @test finished
        @test success(proc)
        @test occursin("reopen=1", fetch(output))
    end
end
