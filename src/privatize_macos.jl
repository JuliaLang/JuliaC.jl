"""
macOS-specific privatization for libjulia.

High-level steps:
1) Copy `libjulia*` and `libjulia-internal*` to salted basenames next to originals.
2) Set each salted library's install_name id to `@rpath/<salted>` and DEP_LIBS with ObjectFile.jl
3) Rewrite all load commands (install_name) in the built artifact and salted libs
   to point to the salted basenames using `@rpath/`.
4) Recreate symlinks
5) Remove originals. Codesigning is handled in bundling.
"""

function privatize_libjulia_macos!(recipe::BundleRecipe, salt::String)
    try
        privatize_libjulia_common!(recipe, MacOSPlatform(), salt)
    catch e
        error("Failed to privatize libjulia on macOS", e)
    end
end

# `otool -L` prints a header per architecture (`<bin>:` or, for fat binaries,
# `<bin> (architecture arm64):`), then one indented `<install name> (...)` line
# per dependency. Install names can contain spaces, so only strip the last
# parenthesized group.
# TODO: read the load commands with a proper tool (ObjectFile.jl / LIEF) instead.
function parse_otool_deps(out::AbstractString)
    deps = String[]
    for line in eachline(IOBuffer(out))
        (isempty(line) || !isspace(first(line))) && continue  # skip headers
        line = strip(line)
        i = endswith(line, ')') ? findlast('(', line) : nothing
        dep = i === nothing ? line : rstrip(line[1:prevind(line, i)])
        isempty(dep) || push!(deps, String(dep))
    end
    return deps
end

# macOS-specific dependency extraction
function get_dependencies_macos(bin::String)
    out = try
        read(`otool -L $(bin)`, String)
    catch
        return String[]
    end
    return parse_otool_deps(out)
end

function install_name_id!(libpath::String, new_id::String)
    run(`install_name_tool -id $(new_id) $(libpath)`)
end

function install_name_change!(binpath::String, old_id::String, new_id::String)
    run(`install_name_tool -change $(old_id) $(new_id) $(binpath)`)
end

# Platform hooks for macOS
plat_ext(::MacOSPlatform) = ".dylib"
plat_dep_prefix(::MacOSPlatform) = "@rpath/"
plat_set_library_id!(::MacOSPlatform, libpath::String, new_id::String) = install_name_id!(libpath, new_id)
plat_install_name_change!(::MacOSPlatform, binpath::String, old::String, new::String) = install_name_change!(binpath, old, new)
plat_get_deps(::MacOSPlatform, bin::String) = get_dependencies_macos(bin)

function _macos_tool(name::AbstractString; sysdir::AbstractString="/usr/bin", which=Sys.which)
    syspath = joinpath(sysdir, name)
    return (isfile(syspath) && (!Sys.isunix() || Sys.isexecutable(syspath))) ? syspath : which(name)
end

function _codesign_bundle!(recipe::BundleRecipe)
    quiet = recipe.link_recipe.image_recipe.quiet
    cs = _macos_tool("codesign")
    xattr = _macos_tool("xattr")
    cs === nothing && return
    libroot = joinpath(recipe.output_dir, recipe.libdir)
    to_sign = String[]
    @assert isdir(libroot)
    for (r, _, files) in walkdir(libroot)
        for f in files
            p = joinpath(r, f)
            if endswith(p, ".dylib")
                push!(to_sign, p)
            end
        end
    end
    # Also sign the primary artifact (exe or dylib)
    @assert isfile(recipe.link_recipe.outname)
    push!(to_sign, recipe.link_recipe.outname)
    # Clear quarantine attributes first
    if xattr !== nothing
        for p in to_sign
            run_with_suppressed_output(`$xattr -dr com.apple.quarantine $p`; quiet) ||
                error("Failed to clear quarantine attributes on $p")
        end
    end
    # Narrow signing set: primary artifact and salted libjulia* copies only
    salted_re = r"^[A-Za-z0-9_-]+_libjulia.*\.(dylib)$"
    filtered = String[]
    for p in unique(to_sign)
        b = basename(p)
        if p == recipe.link_recipe.outname || occursin(salted_re, b)
            push!(filtered, p)
        end
    end
    # Perform deep ad-hoc signing
    for p in filtered
        # Skip symlinks; signing them is unnecessary and noisy
        if islink(p)
            continue
        end
        run_with_suppressed_output(`$cs -f -s - --deep --timestamp=none $p`; quiet) ||
            error("codesign failed for $p")
    end
end
