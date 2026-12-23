using JuliaC

example_recipe() = ImageRecipe(file=joinpath(@__DIR__, "library.jl"),
    project=@__DIR__, output_type="--output-lib", trim_mode="safe", cpu_target="native", quiet=true)

function build_example(dir, img=example_recipe())
    compile_products(img)
    link = LinkRecipe(image_recipe=img, outname=joinpath(dir, "libprebuilt"))
    link_products(link)
    bundle_products(BundleRecipe(link_recipe=link, output_dir=dir))
    lib = joinpath(dir, Sys.iswindows() ? "bin" : "lib", "libprebuilt." * Base.BinaryPlatforms.platform_dlext())
    # The driver lives beside Windows DLLs so the platform loader finds libjulia too.
    mkpath(joinpath(dir, "bin"))
    exe = joinpath(dir, "bin", Sys.iswindows() ? "driver.exe" : "driver")
    libs = Sys.islinux() ? ["-ldl"] : String[]
    run(`$(JuliaC.get_compiler_cmd()) -o $exe $(joinpath(@__DIR__, "driver.c")) $libs`)
    run(`$exe $lib`)
    return lib
end

if abspath(PROGRAM_FILE) == abspath(@__FILE__)
    build_example(mktempdir())
end
