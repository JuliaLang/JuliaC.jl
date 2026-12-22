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
            link = LinkRecipe(image_recipe=img, outname=lib)
            link_products(link)
            bundle_products(BundleRecipe(link_recipe=link, output_dir=dir))
            libpath = joinpath(dir, Sys.iswindows() ? "bin" : "lib",
                               "libhook." * Base.BinaryPlatforms.platform_dlext())
            csrc = joinpath(dir, "driver.c")
            write(csrc, """
                #ifdef _WIN32
                #include <windows.h>
                #define load(p) LoadLibraryA(p)
                #define symbol(h, n) GetProcAddress(h, n)
                #else
                #include <dlfcn.h>
                #define load(p) dlopen(p, RTLD_NOW | RTLD_GLOBAL)
                #define symbol(h, n) dlsym(h, n)
                #endif
                int main(int argc, char **argv) {
                    if (argc != 2) return 2;
                    void *h = load(argv[1]);
                    if (!h) return 3;
                    int (*value)(void) = (int (*)(void))symbol(h, "hook_value");
                    return value && value() == 42 ? 0 : 1;
                }
                """)
            exe = joinpath(dir, "bin", Sys.iswindows() ? "driver.exe" : "driver")
            mkpath(dirname(exe))
            libs = Sys.islinux() ? ["-ldl"] : String[]
            run(`$(JuliaC.get_compiler_cmd()) $(cflags()) -o $exe $csrc $libs`)
            @test success(`$exe $libpath`)

            # Reuse the driver and bundle for a no-op hook with superseded C methods
            # and user bindings that must not collide with the build-script helpers.
            write(source, """
                hook() = 42
                const cmethods = :user
                const initial_modules = :user
                hook_init_modules() = :user
                Base.@ccallable hook_value()::Cint = 1
                Base.@ccallable hook_value()::Cint = hook()
                """)
            write(hook, "code -> false")
            compile_products(img)
            link_products(link)
            bundle_products(BundleRecipe(link_recipe=link, output_dir=dir))
            @test success(`$exe $libpath`)

            buildscript = joinpath(JuliaC.SCRIPTS_DIR, "juliac-buildscript.jl")
            for (body, message, trim) in (
                ("@eval module HookOnly; __init__() = nothing; end; code -> false",
                 "HookOnly", "safe"),
                ("code -> begin; @eval module HookOnly; __init__() = nothing; end; false; end",
                 "HookOnly", "safe"),
                ("code -> begin; @eval hook_value()::Cint = 7; false; end",
                 "replaced an @ccallable method", "safe"),
                ("code -> true", "after 4 passes", "safe"),
                ("code -> begin; Core.eval(Module(), :(module InAnon; __init__() = nothing; end)); false; end",
                 "InAnon", "safe"),
                ("code -> false", "--collect-hook requires trimming", "no"),
            )
                write(hook, body)
                log = IOBuffer()
                cmd = `$(Base.julia_cmd()) --startup-file=no --output-o=$(joinpath(dir, "bad.o")) --output-incremental=no $buildscript --source $source --output-lib --compile-ccallable --trim=$trim --collect-hook $hook`
                @test !success(pipeline(cmd; stdout=log, stderr=log))
                output = String(take!(log))
                @test occursin(message, output)
                message in ("HookOnly", "InAnon") && @test occursin("subprocess", output)
            end
        end
    end
end
