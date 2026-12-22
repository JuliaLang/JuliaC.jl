@testset "Experimental collection hook" begin
    if !isdefined(Base.Compiler, :write_image!)
        @test_skip false
    else
        mktempdir() do dir
            source = joinpath(dir, "library.jl")
            hook = joinpath(dir, "hook.jl")
            write(source, """
                Base.@noinline marker(::Type{T}) where T = ccall(:clock, Cint, ())
                Base.@ccallable hook_value()::Cint = marker(Int)
                """)
            write(hook, """
                let passes = 0
                    code -> begin
                        passes += 1
                        if passes == 1
                            @assert any(ci -> ci isa Core.CodeInstance && ci.def.def.name === :marker, code.codeinfos)
                            image = read(`\$(Base.julia_cmd()) -C native --startup-file=no -e 'print(42)'`, String)
                            @eval marker(::Type{Int}) = Cint(\$(parse(Int, image)))
                            return true
                        end
                        @assert passes == 2
                        false
                    end
                end
                """)
            img = ImageRecipe(file=source, output_type="--output-lib", project=TEST_LIB_PROJ,
                              add_ccallables=true, trim_mode="safe", collect_hook=hook, quiet=true)
            compile_products(img)
            lib = joinpath(dir, "libhook")
            link_products(LinkRecipe(image_recipe=img, outname=lib))
            lib *= "." * Base.BinaryPlatforms.platform_dlext()
            csrc = joinpath(dir, "driver.c")
            write(csrc, "extern int hook_value(void); int main(void) { return hook_value() == 42 ? 0 : 1; }")
            exe = joinpath(dir, Sys.iswindows() ? "driver.exe" : "driver")
            rpath = Sys.isunix() ? ["-Wl,-rpath,$dir"] : String[]
            run(`$(JuliaC.get_compiler_cmd()) -o $exe $csrc $lib $rpath`)
            @test success(`$exe`)

            buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
            for (body, message) in (
                ("@eval module HookOnly; __init__() = nothing; end; code -> false",
                 "HookOnly"),
                ("code -> begin; @eval module HookOnly; __init__() = nothing; end; false; end",
                 "HookOnly"),
                ("code -> begin; @eval hook_value()::Cint = 7; false; end",
                 "replaced an @ccallable method"),
                ("code -> true", "after 4 passes"),
            )
                write(hook, body)
                log = IOBuffer()
                cmd = `$(Base.julia_cmd()) --startup-file=no --output-o=$(joinpath(dir, "bad.o")) --output-incremental=no $buildscript --source $source --output-lib --compile-ccallable --trim=safe --collect-hook $hook`
                @test !success(pipeline(cmd; stdout=log, stderr=log))
                output = String(take!(log))
                @test occursin(message, output)
                message == "HookOnly" && @test occursin("subprocess", output)
            end
        end
    end
end
