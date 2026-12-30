@testset "Windows loader dependency list" begin
    # `fix_libjulia_libpath!` only rewrites bytes, so it is testable on every platform.
    function salted(list, present)
        path = joinpath(mktempdir(), "libjulia.dll")
        write(path, [b"head\0"; codeunits(list); zeros(UInt8, 8); b"tail"])
        JuliaC.fix_libjulia_libpath!(path, present, "abcd1234")
        data = read(path)
        @test data[1:5] == b"head\0" && data[end-11:end] == [zeros(UInt8, 8); b"tail"]
        return String(data[6:end-12])
    end
    prefix = "libgcc_s_seh-1.dll:libopenlibm.dll:@:"
    list = prefix * "@libjulia-internal.dll:@libjulia-codegen.dll:"
    # Entries for shipped DLLs are left alone.
    @test salted(list, ["libjulia.dll", "libjulia-internal.dll", "libjulia-codegen.dll"]) == list
    # The entry for an omitted DLL keeps its place and length but names nothing.
    @test salted(list, ["libjulia.dll", "libjulia-internal.dll"]) ==
        prefix * "@libjulia-internal.dll:@abcd1234________.dll:"
    # Debug builds of Julia suffix the names.
    debug = prefix * "@libjulia-internal-debug.dll:@libjulia-codegen-debug.dll:"
    @test salted(debug, ["libjulia-debug.dll", "libjulia-internal-debug.dll"]) ==
        prefix * "@libjulia-internal-debug.dll:@abcd1234" * "_"^14 * ".dll:"
    @test_throws "could not locate" salted("libgcc_s_seh-1.dll:", String[])
end

@testset "C host output capture" begin
    mktempdir() do dir
        # Simulate termination inside the runtime, rather than a host return code.
        script = "print(stdout, \"before load\\n\"); print(stderr, \"runtime error\\n\"); exit(1)"
        result = capture_c_host(`$(Base.julia_cmd()) --startup-file=no -e $script`, dir, "capture")
        @test !result.timed_out
        @test result.proc.exitcode == 1
        @test result.stdout == "before load\n"
        @test result.stderr == "runtime error\n"
    end
end

@testset "Windows manifest" begin
    dir = mktempdir()
    names = ["libjulia.dll", "libgcc_s_seh-1.dll", "libstdc++-6.dll",
             "libatomic-1.dll", "libzstd-1.dll", "libwinpthread-1.dll", "extra.DLL"]
    for name in [names; "product.dll"; "notes.txt"]
        touch(joinpath(dir, name))
    end
    mkdir(joinpath(dir, "directory.dll"))
    dlls = JuliaC.present_bundled_dlls(dir, joinpath(dir, "product.dll"))
    @test dlls == sort(names)
    xml = String(JuliaC.generate_manifest_xml("test", dlls))
    for name in names
        @test occursin("<file name=\"$name\"></file>", xml)
    end
    @test !occursin("product.dll", xml)
    @test occursin("a&amp;b&quot;c", String(JuliaC.generate_manifest_xml("a&b\"c", [])))
    header = read(joinpath(JuliaC.TEMPLATE_DIR, "rsrc.bin"))
    @test length(header) == 88
    # Three directory levels: RT_MANIFEST (24), resource ID 2, language en-US (0x409).
    @test reinterpret(UInt32, header[17:20])[1] == 24
    @test reinterpret(UInt32, header[41:44])[1] == 2
    @test reinterpret(UInt32, header[65:68])[1] == 0x409
end

@testset "PE manifest resource" begin
    for target in (Sys.iswindows() ? [""] : ["x86_64", "i686"])
        gcc = Sys.iswindows() ? JuliaC.mingw_tool("gcc.exe") : Sys.which("$target-w64-mingw32-gcc")
        objcopy = Sys.iswindows() ? JuliaC.mingw_tool("objcopy.exe") : Sys.which("$target-w64-mingw32-objcopy")
        if gcc === nothing || objcopy === nothing
            @test_skip false # Cross binutils are optional on Unix.
        else
            mktempdir() do dir
                src = joinpath(dir, "fixture.c")
                product = joinpath(dir, "fixture.dll")
                write(src, "int answer(void) { return 42; }")
                compile = `$gcc -shared -o $product $src`
                if Sys.iswindows()
                    compile = addenv(compile, "PATH" => ENV["PATH"] * ";" * JuliaC.mingw_bindir())
                end
                run(compile)
                dlls = ["libjulia.dll", "libgcc_s_seh-1.dll"]
                JuliaC.inject_private_manifest!(product, dlls, "salt"; objcopy)
                open(product) do io
                    seek(io, 0x3c)
                    pe = read(io, UInt32)
                    opt = pe + 24
                    seek(io, opt)
                    magic = read(io, UInt16)
                    seek(io, opt + (magic == 0x20b ? 112 : 96) + 16)
                    rva, size = read(io, UInt32), read(io, UInt32)
                    seekstart(io)
                    oh = only(JuliaC.ObjectFile.readmeta(io))
                    section = JuliaC.ObjectFile.findfirst(JuliaC.ObjectFile.Sections(oh), ".rsrc")
                    @test rva == JuliaC.ObjectFile.section_address(section)
                    @test size == section.section.VirtualSize
                    offset = JuliaC.ObjectFile.section_offset(section)
                    seek(io, offset + 0x48)
                    @test read(io, UInt32) == rva + 88
                    xmlsize = read(io, UInt32)
                    seek(io, offset + 88)
                    @test read(io, xmlsize) == JuliaC.generate_manifest_xml(
                        JuliaC.manifest_identity_for(product, "salt"), dlls)
                end
                @test_throws "already has a `.rsrc` section" JuliaC.inject_private_manifest!(product, dlls, "salt"; objcopy)
            end
        end
    end
end
