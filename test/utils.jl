cflags() = JuliaC.JuliaConfig.march_flags()

# Resolve aliases (including Windows 8.3 names) while the directories still exist.
canonical_dir(dir) = Sys.iswindows() ? lowercase(realpath(dir)) : realpath(dir)

# dlopen `product` in a fresh Julia process, whose own runtime is already resident, and call
# its `jc_add_one`. Returns the process, its combined output, and for each loaded
# libjulia*/libLLVM* library (lowercased basename) the set of directories it is loaded from.
function load_in_julia_process(product)
    snippet = """
        using Libdl
        occursin(Regex("host"), "host") # Ensure the host's PCRE is already loaded.
        h = Libdl.dlopen($(repr(product)), Libdl.RTLD_LOCAL)
        println("RESULT=", ccall(Libdl.dlsym(h, :jc_add_one), Cint, (Cint,), 41))
        println("REGEX=", ccall(Libdl.dlsym(h, :jc_regex_check), Cint, (Cint,), 42))
        println("HOST_REGEX=", occursin(Regex("host"), "host") ? 1 : 0)
        for p in Libdl.dllist()
            b = lowercase(basename(p))
            (startswith(b, "libjulia") || startswith(b, "libllvm") || startswith(b, "libpcre2")) &&
                println("DLL=", b, "|", dirname(p))
        end
        try Libdl.dlclose(h) catch end
        """
    logf = tempname()
    # One handle for both streams: they share a file offset instead of overwriting each other.
    proc = open(logf, "w") do io
        p = run(pipeline(`$(Base.julia_cmd()) --startup-file=no -e $snippet`; stdout=io, stderr=io); wait=false)
        # A loader deadlock must not stall the CI job.
        timedwait(() -> process_exited(p), 180) === :ok || kill(p)
        wait(p)
        p
    end
    output = read(logf, String)
    dirs_by_dll = Dict{String,Set{String}}()
    for m in eachmatch(r"^DLL=([^|]+)\|(.+)$"m, output)
        push!(get!(Set{String}, dirs_by_dll, m.captures[1]), canonical_dir(rstrip(m.captures[2])))
    end
    return (; proc, output, dirs_by_dll)
end
# notrim takes a while so only build one target
const NOTRIM_CPU_TARGET = "generic"

# Keep the host executable and its working directory outside the bundle. Only Windows'
# system directory is on PATH; neither Julia nor the bundle can supply missing imports.
function load_in_c_process(product; other_product=nothing)
    mktempdir() do dir
        host = joinpath(dir, "loadlibrary.exe")
        gcc = JuliaC.mingw_tool("gcc.exe")
        compile = `$gcc -static-libgcc -o $host $(joinpath(@__DIR__, "c", "loadlibrary.c"))`
        run(addenv(compile, "PATH" => ENV["PATH"] * ";" * JuliaC.mingw_bindir()))
        function load(paths, label)
            cmd = Cmd(`$host $(abspath.(paths))`; dir)
            cmd = addenv(cmd, "PATH" => joinpath(ENV["SystemRoot"], "System32"))
            result = capture_c_host(cmd, dir, label)
            @info "C host ($label), Julia $VERSION, $(Sys.ARCH)" exitcode=result.proc.exitcode timed_out=result.timed_out stdout=result.stdout stderr=result.stderr
            return result
        end

        # Only change the manifest: use the same host, directory and runtime DLLs.
        # Require a missing-module error, not just an arbitrary nonzero exit.
        control = joinpath(dirname(product), "negative_" * basename(product))
        objcopy = JuliaC.mingw_tool("objcopy.exe")
        try
            run(`$objcopy --remove-section .rsrc $product $control`)
            narrow = filter(JuliaC.present_bundled_dlls(dirname(product), product)) do dll
                startswith(lowercase(dll), "libjulia") || startswith(lowercase(dll), "libllvm")
            end
            JuliaC.inject_private_manifest!(control, narrow, "control")
            negative = load([control], "libjulia and LLVM only")
            @test !negative.timed_out
            @test negative.proc.exitcode == 3
            @test occursin("LoadLibrary failed: 126", negative.stderr)
        finally
            rm(control; force=true)
        end

        loaded = load([product], "all bundled DLLs")
        @test !loaded.timed_out
        @test success(loaded.proc)
        @test occursin("HOST_OK", loaded.stdout)
        @test occursin("REGEX_RESULT 1", loaded.stdout)
        pcre_dirs(output) = Set(canonical_dir(dirname(m.captures[1]))
                                for m in eachmatch(r"^PCRE_DLL=([^\r\n]+)"m, output))
        @test canonical_dir(dirname(product)) in pcre_dirs(loaded.stdout)
        if other_product !== nothing
            paired = load([product, other_product], "two private runtimes")
            @test !paired.timed_out
            @test success(paired.proc)
            @test occursin("HOST_OK", paired.stdout)
            dirs = pcre_dirs(paired.stdout)
            @test canonical_dir(dirname(product)) != canonical_dir(dirname(other_product))
            @test canonical_dir(dirname(product)) in dirs
            @test canonical_dir(dirname(other_product)) in dirs
        end
    end
end

# Files capture both the C CRT and Julia's direct writes to Windows standard handles.
# Separate files avoid pipe deadlocks, interleaving, and one stream overwriting the other.
function capture_c_host(cmd, dir, label; timeout=180)
    stdout_path = joinpath(dir, label * ".stdout")
    stderr_path = joinpath(dir, label * ".stderr")
    timed_out = false
    proc = open(stdout_path, "w") do out
        open(stderr_path, "w") do err
            p = run(pipeline(cmd; stdout=out, stderr=err); wait=false)
            timed_out = timedwait(() -> process_exited(p), timeout) !== :ok
            timed_out && kill(p)
            wait(p)
            return p
        end
    end
    return (; proc, timed_out, stdout=read(stdout_path, String), stderr=read(stderr_path, String))
end
