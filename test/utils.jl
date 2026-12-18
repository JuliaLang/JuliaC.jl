cflags() = JuliaC.JuliaConfig.march_flags()

# notrim takes a while so only build one target
const NOTRIM_CPU_TARGET = "generic"

# Older Julia versions don't give JuliaC the code of the image
const FINDS_USED_LIBRARIES = isdefined(Base.Compiler, :write_image!)

bundled_files(dir) = Set{String}(file for (_, _, files) in walkdir(dir) for file in files)

# Every dependency Julia ships must be bundled. A missing one goes unnoticed on machines
# with a system copy.
function test_dependencies_bundled(outdir)
    Sys.islinux() || return
    bundled = bundled_files(outdir)
    installed = Set{String}()
    for dir in (JuliaC.JuliaConfig.private_libDir(), JuliaC.JuliaConfig.libDir())
        isdir(dir) && union!(installed, readdir(dir))
    end
    # `libgcc_s.so` is a linker script, not ELF
    is_elf(path) = open(io -> read(io, 4) == b"\x7fELF", path, "r")
    for (root, _, files) in walkdir(outdir), file in files
        path = joinpath(root, file)
        !islink(path) && is_elf(path) || continue
        needed = readchomp(`$(LIEF_Patchelf_jll.lief_patchelf()) --print-needed $path`)
        for dep in split(needed, '\n'; keepempty=false)
            dep in installed || continue # from the system
            @test dep in bundled
        end
    end
end
