# Magic rpath strings:
#   @julia  - Use absolute paths to the Julia installation's libraries (for non-bundled builds)
#   @bundle - Use relative rpaths for standard bundle layout (../lib on Unix, bin on Windows)
const RPATH_JULIA = "@julia"
const RPATH_BUNDLE = "@bundle"

function get_rpath(recipe::LinkRecipe)
    rpath = recipe.rpath

    if Sys.iswindows() && (rpath == RPATH_JULIA || rpath == RPATH_BUNDLE)
        return String[] # only (loader) default rpath is supported on Windows
    end

    if rpath == RPATH_JULIA
        # Handle @julia magic string - absolute paths to Julia installation
        return ["-Wl,-rpath," * JuliaConfig.libDir(),
                "-Wl,-rpath," * JuliaConfig.private_libDir()]
    elseif rpath == RPATH_BUNDLE
        # Handle @bundle magic string - standard bundle layout
        rpath = joinpath("..", "lib")
    end

    if Sys.isapple()
        base = "@loader_path/"
    elseif Sys.islinux()
        base = "\$ORIGIN/"
    else
        @warn "get_rpath not implemented for this platform"
        return String[]
    end

    # Emit rpaths for both base path and julia subdirectory
    return ["-Wl,-rpath," * base * rpath,
            "-Wl,-rpath," * base * joinpath(rpath, "julia")]
end

links_natively(recipe::ImageRecipe) = any(link -> link.first != "lazy", recipe.links)

# The directory and file name of a library linked dynamic (see `write_link_inputs`), or
# `nothing` for the linker to find it by name
function native_library_dir_name(lib::Dict{String,Any}, library_dirs::Vector{String})
    root = get(lib, "root", nothing)
    path = get(lib, "path", "")
    if root == "julia"
        # where `BundledLazyLibraryPath` finds it
        shlibdir = isdefined(Base.Libc.Libdl, :private_shlibdir) ?
            Base.Libc.Libdl.private_shlibdir() : JuliaConfig.private_libDir()
        return dirname(joinpath(shlibdir, path)), basename(path)
    end
    if root == "artifact"
        dir = joinpath(Pkg.Artifacts.artifact_path(Base.SHA1(lib["artifact"])), dirname(path))
        return dir, basename(path)
    end
    isabspath(path) && return dirname(path), basename(path)
    # a name, searched for in the library directories
    dlext = Base.BinaryPlatforms.platform_dlext()
    names = unique!(filter!(!isempty, [path, path * "." * dlext, "lib" * lib["name"] * "." * dlext]))
    for dir in library_dirs, name in names
        isfile(joinpath(dir, name)) && return abspath(dir), name
    end
    return nothing
end

# The linker arguments, rpaths and files to bundle of the libraries the image links natively
function native_link_inputs(recipe::LinkRecipe)
    image_recipe = recipe.image_recipe
    args, rpaths, bundled = String[], String[], String[]
    inputs = image_recipe.link_inputs_path
    (links_natively(image_recipe) && inputs !== nothing) || return args, rpaths, bundled
    append!(args, ["-L" * dir for dir in recipe.library_dirs])
    # A bundle finds its libraries relative to the binary, in the layout of `bundle_products`
    relative = recipe.rpath != RPATH_JULIA && !Sys.iswindows()
    origin = Sys.isapple() ? "@loader_path" : "\$ORIGIN"
    archives, system_deps = String[], String[]
    for lib in get(TOML.parsefile(inputs), "library", Any[])
        if lib["linkage"] == "static"
            push!(archives, lib["archive"])
            append!(system_deps, get(lib, "system_deps", String[]))
            continue
        end
        located = native_library_dir_name(lib, recipe.library_dirs)
        if located === nothing || Sys.iswindows()
            push!(args, "-l" * lib["name"])
            continue
        end
        dir, name = located
        file = joinpath(dir, name)
        isfile(file) || error("the library $(lib["name"]) linked dynamic is not at $file")
        # With `-l:`, the library is needed by its file name rather than by its path
        Sys.islinux() ? append!(args, ["-L" * dir, "-l:" * name]) : push!(args, file)
        root = get(lib, "root", nothing)
        if root == "julia"
            # Julia's private library directory is on the rpath already
        elseif root == "artifact"
            push!(rpaths, relative ?
                  join(filter!(!isempty, [origin, "..", "share", "julia", "artifacts", lib["artifact"],
                                          dirname(lib["path"])]), "/") :
                  dir)
        elseif relative
            push!(bundled, file)
        else
            push!(rpaths, dir)
        end
    end
    # Archives first (resolved from the inputs to their right), in a group so that they may
    # refer to each other, then the system libraries they need
    archive_args = length(archives) > 1 && Sys.islinux() ?
        ["-Wl,--start-group"; archives; "-Wl,--end-group"] : archives
    return [archive_args; args; ["-l" * dep for dep in unique!(system_deps)]], unique!(rpaths), bundled
end

function get_compiler_cmd(; cplusplus::Bool=false)
    # Parsed like `CC`: quote a compiler path containing spaces or backslashes,
    # e.g. `JULIA_CC="'/path/to some/cc' --flag"`.
    cc = get(ENV, "JULIA_CC", nothing)
    path = nothing
    if cc !== nothing
        compiler_cmd = Cmd(Base.shell_split(cc))
        path = nothing
    else
        @static if Sys.iswindows()
            path = joinpath(LazyArtifacts.artifact"mingw-w64",
                            "extracted_files",
                            (Int==Int64 ? "mingw64" : "mingw32"),
                            "bin",
                            cplusplus ? "g++.exe" : "gcc.exe")
            compiler_cmd = `$path`
        else
            compilers_cpp = ("g++", "clang++")
            compilers_c = ("gcc", "clang")
            found_compiler = false
            if cplusplus
                for compiler in compilers_cpp
                    if Sys.which(compiler) !== nothing
                        compiler_cmd = `$compiler`
                        found_compiler = true
                        break
                    end
                end
            end
            if !found_compiler
                for compiler in compilers_c
                    if Sys.which(compiler) !== nothing
                        compiler_cmd = `$compiler`
                        found_compiler = true
                        break
                    end
                end
            end
            found_compiler || error("could not find a compiler, looked for ",
                join(((cplusplus ? compilers_cpp : ())..., compilers_c...), ", ", " and "))
        end
    end
    if path !== nothing
        compiler_cmd = addenv(compiler_cmd, "PATH" => string(ENV["PATH"], ";", dirname(path)))
    end
    return compiler_cmd
end

function link_products(recipe::LinkRecipe)
    link_start = time_ns()
    image_recipe = recipe.image_recipe

    # Validate that linking makes sense for this output type
    if image_recipe.output_type == "--output-o" || image_recipe.output_type == "--output-bc"
        error("Cannot link $(image_recipe.output_type) output type. $(image_recipe.output_type) generates object files/archives that don't require linking. Use compile_products() directly instead of link_products().")
    end
    if image_recipe.output_type == "--output-lib" || image_recipe.output_type == "--output-sysimage"
        of, ext = splitext(recipe.outname)
        soext = "." * Base.BinaryPlatforms.platform_dlext()
        if ext == ""
            # User provided no extension - add the platform-specific extension
            recipe.outname = of * soext
        elseif ext != soext
            # User provided wrong extension - this is an error
            error("Invalid file extension '$(ext)' for $(image_recipe.output_type). Expected '$(soext)' for this platform.")
        end
    end
    # Ensure .exe suffix for executables on Windows
    if Sys.iswindows()
        if image_recipe.output_type == "--output-exe"
            of, ext = splitext(recipe.outname)
            if ext == ""
                # User provided no extension - add .exe for Windows executables
                recipe.outname = of * ".exe"
            elseif lowercase(ext) != ".exe"
                # User provided wrong extension - this is an error
                error("Invalid file extension '$(ext)' for $(image_recipe.output_type). Expected '.exe' for Windows executables.")
            end
        end
    end
    rpath_flags = get_rpath(recipe)
    native_args, native_rpaths, recipe.bundled_libraries = native_link_inputs(recipe)
    append!(rpath_flags, ["-Wl,-rpath," * dir for dir in native_rpaths])
    julia_libs = Base.isdebugbuild() ? ["-ljulia-debug", "-ljulia-internal-debug"] : ["-ljulia", "-ljulia-internal"]
    compiler_cmd = get_compiler_cmd()
    allflags = JuliaConfig.allflags(; framework=false, rpath=false)
    try
        mkpath(dirname(recipe.outname))
        is_shared_output = image_recipe.output_type != "--output-exe"
        # Base command
        cmd2 = `$(compiler_cmd)`
        for f in recipe.ld_flags
            cmd2 = `$cmd2 $f`
        end
        cmd2 = `$cmd2 $(allflags) $(rpath_flags) -o $(recipe.outname)`
        if is_shared_output
            cmd2 = `$cmd2 -shared`
        end
        # Link in the whole archive and user-provided objects, then undo WHOLE_ARCHIVE
        cmd2 = `$cmd2 -Wl,$(Base.Linking.WHOLE_ARCHIVE) $(image_recipe.img_path) $(image_recipe.extra_objects) -Wl,$(Base.Linking.NO_WHOLE_ARCHIVE)`
        # Libraries that the image links natively
        cmd2 = `$cmd2 $(native_args) $(julia_libs)`
        if Sys.ARCH === :i686
            # On 32-bit x86, Julia's 64-bit atomics require libatomic
            cmd2 = `$cmd2 -latomic`
            # On 32-bit x86, float math (e.g. floorf) can become a libcall to libm
            cmd2 = `$cmd2 -lm`
        end
        # Platform-specific linker flags
        lib_name = basename(recipe.outname)
        if Sys.iswindows()
            lib_basename, _ = splitext(lib_name)
            import_lib_path = joinpath(dirname(recipe.outname), lib_basename * ".dll.a")
            cmd2 = `$cmd2 -Wl,--out-implib=$(import_lib_path)`
        elseif Sys.isapple()
            cmd2 = `$cmd2 -Wl,-install_name,@rpath/$(lib_name)`
        elseif Sys.islinux()
            # Link libm if the compiled code references math symbols, e.g. with --cpu-target=generic
            cmd2 = `$cmd2 -Wl,-soname,$(lib_name) -Wl,--as-needed -lm`
        end
        image_recipe.verbose && println("Running: $cmd2")
        run_with_suppressed_output(cmd2; quiet=image_recipe.quiet) ||
            error("linker invocation failed")
    catch e
        error("\nCompilation failed: ", e)
    end
    image_recipe.verbose && println("Linking took $((time_ns() - link_start)/1e9) s")
    if image_recipe.verbose
        @assert isfile(recipe.outname)
        out_sz = stat(recipe.outname).size
        println("Linked artifact size: ", Base.format_bytes(out_sz))
    end
end
