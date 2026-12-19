# Julia 1.14 lists the libraries its runtime needs; older versions use PackageCompiler's
# hardcoded list. The Base functions are internal, so check for them rather than for a version.
const _JULIA_DECLARES_RUNTIME_LIBRARIES = isdefined(Base.Linking, :runtime_libraries)

"""
    runtime_libraries(; codegen::Bool=true) -> Vector{String}

Paths of the shared libraries, including version symlinks, that a program embedding this
Julia's runtime needs. `codegen=false` (for `--trim`) leaves out `libjulia-codegen` and LLVM.
Requires Julia 1.14.
"""
function runtime_libraries(; codegen::Bool=true)
    components = codegen ? Base.Linking.DEFAULT_COMPONENTS :
                           filter(!=(:codegen), Base.Linking.DEFAULT_COMPONENTS)
    libs = Base.Linking.runtime_libraries(; optional_components = components)

    # HACK: Base loads PCRE as `libpcre2-8.dll` (unversioned DLL) on Windows, which
    #       is not bundled / reported by `runtime_libraries(...)` by default.
    # TODO: Remove when JuliaLang/julia#63686 is merged
    if Sys.iswindows()
        pcre = joinpath(Sys.BINDIR, "libpcre2-8.dll")
        isfile(pcre) && !any(lib -> samefile(lib, pcre), libs) && push!(libs, pcre)
    end

    return libs
end

"""
    stdlib_libraries(stdlib) -> Vector{String}

Paths of the shared libraries that `stdlib` (e.g. `OpenBLAS_jll`) ships inside the Julia
installation rather than as an artifact. Requires Julia 1.14.
"""
function stdlib_libraries(stdlib::AbstractString)
    # PackageCompiler 2.4.6 asks the JLL for its libraries; older versions have a table
    if isdefined(PackageCompiler, :stdlib_jll_files)
        endswith(stdlib, "_jll") || return String[]
        # on Windows the DLLs are in `Sys.BINDIR`, not the private libdir
        for dir in Base.Linking.library_dirs()
            files = PackageCompiler.stdlib_jll_files(String(stdlib), dir)
            isempty(files) || return files
        end
        return String[]
    end
    return Base.Linking.library_files(get(Vector{String}, PackageCompiler.jll_mapping, stdlib))
end

"""
    bundle_libraries(recipe::BundleRecipe, stdlibs) -> PackageCompiler.BundledLibraries

Copy the runtime libraries and those of `stdlibs` into the bundle, at the same path relative
to the library directory as in the installation, which is where `libjulia` looks for them.
Requires Julia 1.14.
"""
function bundle_libraries(recipe::BundleRecipe, stdlibs)
    # create `lib/julia` even when a source build keeps its libraries in `lib`
    Sys.isunix() && mkpath(joinpath(recipe.output_dir::String, recipe.libdir, "julia"))
    codegen = !is_trim_enabled(recipe.link_recipe.image_recipe)
    base_dests = _install_libraries(recipe, runtime_libraries(; codegen))
    stdlib_dests = Pair{String, Vector{String}}[]
    for stdlib in stdlibs
        # the runtime already needs some of them, e.g. `libgmp` of `GMP_jll`
        dests = setdiff!(_install_libraries(recipe, stdlib_libraries(stdlib)), base_dests)
        isempty(dests) || push!(stdlib_dests, stdlib => dests)
    end
    return PackageCompiler.BundledLibraries(base_dests, stdlib_dests)
end

_install_libraries(recipe::BundleRecipe, libs::Vector{String}) =
    unique!(String[_install_library(recipe, lib) for lib in libs])

# Copy `src` into the bundle, keeping links to siblings as links; return the destination.
function _install_library(recipe::BundleRecipe, src::String)
    dest = _bundle_destination(recipe, src)
    (isfile(dest) || islink(dest)) && return dest
    mkpath(dirname(dest))
    if islink(src)
        target = readlink(src)
        if basename(target) == target # e.g. `libjulia.so.1`
            symlink(target, dest)
            return dest
        end
    end
    cp(src, dest; force=true, follow_symlinks=true)
    return dest
end

function _bundle_destination(recipe::BundleRecipe, lib::String)
    # `bin` on Windows, `lib` elsewhere
    rel = relpath(dirname(lib), JuliaConfig.libDir())
    # outside the library directory: use `julia/`, where the loader looks
    startswith(rel, "..") && (rel = "julia")
    return normpath(joinpath(recipe.output_dir::String, recipe.libdir, rel, basename(lib)))
end
