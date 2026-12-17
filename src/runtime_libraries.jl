# Julia 1.14 lists the libraries its runtime needs; older versions use PackageCompiler's
# hardcoded list. The Base functions are internal, so check for them rather than for a version.
const _JULIA_DECLARES_RUNTIME_LIBRARIES = isdefined(Base.Linking, :runtime_libraries)

"""
    runtime_libraries(; codegen::Bool=true, compiler_support::Bool=true) -> Vector{String}

Paths of the shared libraries, including version symlinks, that a program embedding this
Julia's runtime needs. `codegen=false` (for `--trim`) leaves out `libjulia-codegen` and LLVM.
`compiler_support=false` leaves out those that only other libraries need, like `libgfortran`.
Requires Julia 1.14.
"""
function runtime_libraries(; codegen::Bool=true, compiler_support::Bool=true)
    components = filter(Base.Linking.DEFAULT_COMPONENTS) do component
        (codegen || component !== :codegen) && (compiler_support || component !== :compiler_support)
    end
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
stdlib_libraries(stdlib::AbstractString) =
    Base.Linking.library_files(get(Vector{String}, PackageCompiler.jll_mapping, stdlib))

used_libraries_file(recipe::ImageRecipe) = joinpath(recipe.instantiated_project, "juliac-used-libraries")

"""
    jll_dependencies(ctx) -> Set{String}

Names of the standard library JLLs that a package depends on, and of those that they depend
on. The code of a program doesn't show if the binaries of another JLL need their libraries.
"""
function jll_dependencies(ctx)
    manifest = ctx.env.manifest
    jlls = Set{String}()
    function add_deps!(deps)
        for (name, uuid) in deps
            endswith(name, "_jll") && Pkg.Types.is_stdlib(uuid) && !(name in jlls) || continue
            push!(jlls, name)
            haskey(manifest, uuid) && add_deps!(manifest[uuid].deps)
        end
    end
    add_deps!(ctx.env.project.deps)
    for (uuid, pkg) in manifest
        Pkg.Types.is_stdlib(uuid) || add_deps!(pkg.deps)
    end
    # LinearAlgebra makes libblastrampoline use OpenBLAS
    "libblastrampoline_jll" in jlls && push!(jlls, "OpenBLAS_jll", "CompilerSupportLibraries_jll")
    return jlls
end

"""
    bundle_libraries(recipe::BundleRecipe, ctx, stdlibs; has_artifacts::Bool) -> PackageCompiler.BundledLibraries

Copy the runtime libraries and those of `stdlibs` into the bundle, at the same path relative
to the library directory as in the installation, which is where `libjulia` looks for them.
Leave out those that a trimmed image doesn't use, if that is known.
Requires Julia 1.14.
"""
function bundle_libraries(recipe::BundleRecipe, ctx, stdlibs; has_artifacts::Bool)
    # create `lib/julia` even when a source build keeps its libraries in `lib`
    Sys.isunix() && mkpath(joinpath(recipe.output_dir::String, recipe.libdir, "julia"))
    image_recipe = recipe.link_recipe.image_recipe
    codegen = !is_trim_enabled(image_recipe)
    groups = Pair{String,Vector{String}}[stdlib => stdlib_libraries(stdlib) for stdlib in stdlibs]
    used_file = used_libraries_file(image_recipe)
    if is_trim_enabled(image_recipe) && isfile(used_file)
        used = Base.Linking.library_files(readlines(used_file))
        jlls = jll_dependencies(ctx)
        for (stdlib, libs) in groups
            stdlib in jlls || intersect!(libs, used)
        end
        # the binaries in artifacts may need the compiler support libraries
        base = runtime_libraries(; codegen, compiler_support =
                                 has_artifacts || "CompilerSupportLibraries_jll" in jlls)
        push!(groups, "other" => setdiff(used, base, last.(groups)...))
    else
        base = runtime_libraries(; codegen)
    end
    base_dests = _install_libraries(recipe, base)
    stdlib_dests = Pair{String, Vector{String}}[]
    for (stdlib, libs) in groups
        dests = _install_libraries(recipe, libs)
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
