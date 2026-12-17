const BLAS_JLLS = ("OpenBLAS_jll", "libblastrampoline_jll")

"""
    needs_blas(recipe::ImageRecipe, ctx) -> Bool

Whether a trimmed image calls BLAS or LAPACK, or a package in its manifest has a library that
may need them. LinearAlgebra is in the system image, so a program can call them without
depending on it.
"""
function needs_blas(recipe::ImageRecipe, ctx)
    # Julia 1.12 can't start without BLAS. The names below are only distinctive with the suffix.
    (VERSION >= v"1.13-" && Base.USE_BLAS64) || return true
    for (_, pkg) in ctx.env.manifest
        pkg.name in ("LinearAlgebra", BLAS_JLLS...) && continue
        any(in(BLAS_JLLS), keys(pkg.deps)) && return true
    end
    # Names of routines, like `dgemm_64_` and `cblas_zdotc_sub64_`
    return occursin(r"[sdcz][a-z0-9]+_(sub)?64_(?![A-Za-z0-9_])", read(recipe.img_path, String))
end

function bundle_products(recipe::BundleRecipe)
    bundle_start = time_ns()

    # Validate that bundling makes sense for this output type
    output_type = recipe.link_recipe.image_recipe.output_type
    if output_type == "--output-o" || output_type == "--output-bc"
        error("Cannot bundle $(output_type) output type. $(output_type) generates object files/archives that don't require bundling. Use compile_products() directly instead of bundle_products().")
    end

    if recipe.output_dir === nothing
        return
    end

    # Ensure the bundle output directory exists
    mkpath(recipe.output_dir)

    # Create julia subdirectory for bundled libraries under lib/ (or bin/ on Windows).
    image_recipe = recipe.link_recipe.image_recipe
    quiet = image_recipe.quiet

    # Bundle from the temporary project, where we compiled from
    @assert !isempty(image_recipe.instantiated_project) "project was not copied / instantiated"
    ctx2 = PackageCompiler.create_pkg_context(image_recipe.instantiated_project)
    stdlibs = unique(vcat(PackageCompiler.gather_stdlibs_project(ctx2),
                          intersect(PackageCompiler._STDLIBS, map(x->x.name, Base._sysimage_modules))))
    if is_trim_enabled(image_recipe) && !needs_blas(image_recipe, ctx2)
        setdiff!(stdlibs, BLAS_JLLS)
    end
    libs_info = _JULIA_DECLARES_RUNTIME_LIBRARIES ? bundle_libraries(recipe, stdlibs) :
                PackageCompiler.bundle_julia_libraries(recipe.output_dir, stdlibs; quiet)
    artifacts_info = PackageCompiler.bundle_artifacts(ctx2, recipe.output_dir;
            include_lazy_artifacts=recipe.bundle_lazy_artifacts, quiet) # Lazy artifacts
    PackageCompiler.bundle_cert(recipe.output_dir) # SSL certificates

    # Re-home bundled libraries into the desired bundle layout
    libdir = recipe.libdir
    # Move `<output_dir>/julia` -> `<output_dir>/<libdir>/julia`
    src_julia_dir = joinpath(recipe.output_dir, "julia")
    if isdir(src_julia_dir)
        dest_root = joinpath(recipe.output_dir, libdir)
        mkpath(dest_root)
        dest_julia_dir = joinpath(dest_root, "julia")
        if abspath(src_julia_dir) != abspath(dest_julia_dir)
            if isdir(dest_julia_dir)
                # Track this directory for removal in the consolidation function
                dirs_to_remove = [dest_julia_dir]
            else
                dirs_to_remove = String[]
            end
            mv(src_julia_dir, dest_julia_dir; force=true)
        else
            dirs_to_remove = String[]
        end
        # On Windows, place required DLLs next to the executable (in bin/) for loader discovery
        if Sys.iswindows()
            bindir = dest_root
            # Recursively copy .dll files from julia dir into bin root
            for (root, _, files) in walkdir(dest_julia_dir)
                for f in files
                    if endswith(f, ".dll")
                        src = joinpath(root, f)
                        dst = joinpath(bindir, f)
                        cp(src, dst; force=true)
                    end
                end
            end
        end
    else
        dirs_to_remove = String[]
    end

    # Determine where to place the built product within the bundle
    outname = recipe.link_recipe.outname
    is_exe = recipe.link_recipe.image_recipe.output_type == "--output-exe"
    bindir = Sys.iswindows() ? libdir : "bin"
    dest_dir = is_exe ? joinpath(recipe.output_dir, bindir) : joinpath(recipe.output_dir, libdir)
    mkpath(dest_dir)
    dest = joinpath(dest_dir, basename(outname))
    if abspath(outname) != abspath(dest)
        mv(outname, dest; force=true)
        recipe.link_recipe.outname = dest
    end

    # Perform library removal operations
    remove_unnecessary_libraries(recipe)

    # Optional privatization of libjulia: single entry point dispatching per-OS (disabled by default)
    if is_privatize_enabled(recipe)
        privatize_libjulia!(recipe)
    end

    # On macOS, codesign the bundled binaries to avoid Gatekeeper kills when loading
    if Sys.isapple()
        _codesign_bundle!(recipe)
    end

    # Now perform all directory removals at once
    for dir in dirs_to_remove
        rm(dir; force=true, recursive=true)
    end

    # Print the bundle size tables now that codegen libraries have been pruned
    # and any privatization applied, so the sizes reflect the final bundle.
    quiet || PackageCompiler.print_bundle_info(libs_info, artifacts_info)

    # Don't leak a value here: `@main` treats a returned `Bool` (`Bool <: Integer`)
    # as a process exit code, so `quiet || ...` returning `true` would exit 1.
    return nothing
end

function remove_unnecessary_libraries(recipe::BundleRecipe)
    bundle_root = recipe.output_dir
    julia_dir = joinpath(bundle_root, recipe.libdir)
    !isdir(julia_dir) && return
    # PackageCompiler (Julia < 1.14) copies codegen libraries even into trimmed bundles
    if is_trim_enabled(recipe.link_recipe.image_recipe)
        for (root, _, files) in walkdir(julia_dir)
            for f in files
                if occursin("libLLVM", f) || occursin("libjulia-codegen", f)
                    rm(joinpath(root, f); force=true)
                end
            end
        end
    end
end

function privatize_libjulia!(recipe::BundleRecipe)
    salt = salt_for(recipe)
    if Sys.isapple()
        privatize_libjulia_macos!(recipe, salt)
    elseif Sys.islinux()
        privatize_libjulia_linux!(recipe, salt)
    else
        @warn "Privatization not implemented for this OS"
    end
end



