# This file is a part of Julia. License is MIT: https://julialang.org/license

# The products of JLL packages, from their `JLL.toml` records, for the libraries linked static
#
# A build of a record binds an artifact (`artifact.treehash`) or a directory of the Julia
# installation (`artifact.bundled_path`), and each library product states its `linkage`
# (`dynamic` or `static`). Records written before those fields existed are read with defaults:
# no artifact table means the build's products are bundled, and a product is dynamic.

import Artifacts
using Base.BinaryPlatforms: AbstractPlatform, HostPlatform, Platform, select_platform, arch

# The packages of the environment, from its manifest
function environment_packages()
    pkgs = Base.PkgId[]
    project = Base.active_project()
    manifest = project === nothing ? nothing : Base.project_file_manifest_path(project)
    (manifest === nothing || !isfile(manifest)) && return pkgs
    for (name, entries) in Base.get_deps(Base.parsed_toml(manifest)), entry in entries
        uuid = get(entry, "uuid", nothing)
        uuid isa String && push!(pkgs, Base.PkgId(Base.UUID(uuid), String(name)))
    end
    return pkgs
end

# The package `pkgname` of the environment, or `nothing`
function environment_package(pkgname::AbstractString)
    pkgid = Base.identify_package(String(pkgname))
    pkgid === nothing || return pkgid
    i = findfirst(pkg -> pkg.name == pkgname, environment_packages())
    return i === nothing ? nothing : environment_packages()[i]
end

# The record of a package, or `nothing` if it has none
function load_jll_record(pkgname::AbstractString)
    pkgid = environment_package(pkgname)
    return pkgid === nothing ? nothing : load_jll_record(pkgid)
end
function load_jll_record(pkgid::Base.PkgId)
    entry = Base.locate_package(pkgid)
    entry === nothing && return nothing
    path = joinpath(dirname(dirname(entry)), "JLL.toml")
    isfile(path) || return nothing
    record = Base.parsed_toml(path)
    fmt = get(record, "format_version", nothing)
    if fmt !== nothing
        ver = fmt isa AbstractString ? tryparse(VersionNumber, fmt) : nothing
        ver isa VersionNumber && ver.major == 1 ||
            foreign_link_error("$path has an unsupported format_version $(repr(fmt))")
    end
    haskey(record, "builds") || return nothing
    return record
end

# The packages of the environment with a record
environment_jll_packages() =
    sort!(String[pkg.name for pkg in environment_packages() if load_jll_record(pkg) !== nothing])

# The library products of a build, as (name, linkage, entry)
function build_library_entries(build)
    entries = Tuple{String,String,Any}[]
    for p in get(build, "products", Any[])
        p isa Dict || continue
        get(p, "type", "library") == "library" || continue
        name = get(p, "name", nothing)
        name isa String || continue
        push!(entries, (name, String(get(p, "linkage", "dynamic")), p))
    end
    return entries
end

# The git tree hash of the artifact of a build, or `nothing` for a bundled build
function build_artifact_hash(build)
    binding = get(build, "artifact", nothing)
    binding isa Dict || return nothing
    treehash = get(binding, "treehash", nothing)
    treehash isa String || return nothing
    return Base.SHA1(chopprefix(treehash, "sha1:"))
end

# The directory that the paths of the products of a build are in
function build_directory(build)
    hash = build_artifact_hash(build)
    hash === nothing || return Artifacts.artifact_path(hash)
    binding = get(build, "artifact", nothing)
    bundled = binding isa Dict ? String(get(binding, "bundled_path", "private_shlibdir")) :
              "private_shlibdir"
    bundled == "private_shlibdir" && return Base.Libc.Libdl.private_shlibdir()
    bundled == "private_libdir" && return dirname(Base.Libc.Libdl.dlpath("libjulia"))
    bundled == "private_bindir" && return Sys.BINDIR
    foreign_link_error("a JLL record build has an unsupported bundled_path $(repr(bundled))")
end

# Keys of a build that are data rather than platform tags
const BUILD_DATA_KEYS = ("location", "platform", "platforms", "name", "src_version", "lazy")

# The build of a record for `host`: the build whose artifact is installed, or else the best
# match for the platform
function select_build(record::Dict{String,Any}, host::AbstractPlatform = HostPlatform())
    builds = record["builds"]
    installed = filter(builds) do build
        hash = build_artifact_hash(build)
        hash !== nothing && Artifacts.artifact_exists(hash)
    end
    length(installed) == 1 && return installed[1]
    candidates = isempty(installed) ? builds : installed
    dict = Dict{Platform,Any}()
    wildcard = nothing
    for build in candidates
        if haskey(build, "platform")
            dict[parse(Platform, build["platform"]::String)] = build
        elseif haskey(build, "platforms")
            for triplet in build["platforms"]
                dict[parse(Platform, triplet::String)] = build
            end
        elseif haskey(build, "os")
            tags = Dict{Symbol,String}()
            for (k, v) in build
                (v isa String && !(k in BUILD_DATA_KEYS) && k != "os" && k != "arch") || continue
                tags[Symbol(k)] = v
            end
            dict[Platform(get(build, "arch", arch(host)), build["os"]; tags...)] = build
        else
            wildcard = build
        end
    end
    build = select_platform(dict, host)
    return build === nothing ? wildcard : build
end

# Whether a dynamic library product of a record is the file `file` (see `library_file`)
function is_record_product(file, build, entry)
    path = get(entry, "path", nothing)
    if file.root isa Base.SHA1
        return build_artifact_hash(build) == file.root && path isa String && file.path !== nothing &&
               normpath(path) == normpath(file.path)
    end
    file.filename === nothing && return false
    return get(entry, "soname", nothing) == file.filename ||
           (path isa String && basename(path) == file.filename)
end

# The (package, product) of the JLL product whose library is `lib`. `pkg` and `product` are
# given if `spec` is `Pkg.lib`.
function find_jll_product(@nospecialize(lib), spec::String)
    if occursin('.', spec)
        pkgname, product = split(spec, '.'; limit=2)
        load_jll_record(pkgname) === nothing &&
            foreign_link_error("`static:$spec`: $pkgname has no JLL.toml record")
        return String(pkgname), String(product)
    end
    file = library_file(lib)
    matches = Tuple{String,String}[]
    for pkgname in environment_jll_packages()
        build = select_build(load_jll_record(pkgname))
        build === nothing && continue
        for (name, linkage, entry) in build_library_entries(build)
            linkage == "dynamic" && is_record_product(file, build, entry) &&
                push!(matches, (pkgname, name))
        end
    end
    isempty(matches) &&
        foreign_link_error("`static:$spec`: no JLL.toml record of the environment has the library $(file.filename)")
    length(unique!(matches)) == 1 ||
        foreign_link_error("`static:$spec` is ambiguous: it is $(join(["$p.$n" for (p, n) in matches], ", "))")
    return matches[1]
end

# The link inputs of the static library of the product `product` of `pkgname`, and of the
# products it depends on (static where they have a static library), as dictionaries for
# `write_link_inputs`
function jll_static_inputs!(inputs::Vector{Dict{String,Any}}, seen::Set{String},
                            pkgname::String, product::String; dependency::Bool = false)
    key = "$pkgname.$product"
    key in seen && return inputs
    push!(seen, key)
    record = load_jll_record(pkgname)
    record === nothing && foreign_link_error("$pkgname has no JLL.toml record")
    build = select_build(record)
    build === nothing && foreign_link_error("$pkgname has no build for this platform")
    entries = Dict(linkage => entry for (name, linkage, entry) in build_library_entries(build)
                   if name == product)
    isempty(entries) && foreign_link_error("$key is not a library product for this platform")
    dir = build_directory(build)
    entry = get(entries, "static", nothing)
    entry === nothing && !dependency &&
        foreign_link_error("$key has no static library for this platform")
    if entry !== nothing
        path = joinpath(dir, String(entry["path"]))
        isfile(path) || foreign_link_error("the static library of $key is not at $path")
        push!(inputs, Dict{String,Any}("name" => product, "linkage" => "static",
                                       "archive" => path,
                                       "system_deps" => Vector{String}(get(entry, "system_deps", String[]))))
    else
        # a dependency with no static library is linked dynamically
        entry = get(entries, "dynamic", nothing)
        entry === nothing && foreign_link_error("$key has no library for this platform")
        path = String(get(entry, "path", get(entry, "soname", "")))
        hash = build_artifact_hash(build)
        push!(inputs, Dict{String,Any}("name" => product, "linkage" => "dynamic",
                                       "root" => hash === nothing ? "julia" : "artifact",
                                       "artifact" => hash === nothing ? "" : string(hash),
                                       "path" => path))
    end
    for dep in get(entry, "deps", String[])
        parts = split(dep, '.'; limit=2)
        deppkg, depprod = length(parts) == 2 ? (String(parts[1]), String(parts[2])) : (pkgname, String(dep))
        jll_static_inputs!(inputs, seen, deppkg, depprod; dependency = true)
    end
    return inputs
end
