# This file is a part of Julia. License is MIT: https://julialang.org/license

# Link modes of the libraries of the image's foreign symbol references, the report of the
# references, and the link inputs of the libraries linked natively. A reference here has the
# `kind`, `symbol` and `library` that `Compiler.resolve_foreign_symbol` gives, and its `ci`.

isdefined(Main, :escape_string_json) || include(joinpath(@__DIR__, "..", "abi_export.jl"))
include(joinpath(@__DIR__, "juliac-library-files.jl"))

# How a library of the image is linked: `mode` is `static`, `dynamic` or `lazy`, chosen by
# `spec` (`all` for the default)
struct LibraryLink
    library::Any
    mode::String
    spec::String
end

# The name that `-l<name>` gives for a library file: no `lib` prefix, extension or version
# (`libfoo.so.1` and `foo.dll` are both `foo`)
function short_library_name(file::String)
    name = chopprefix(file, "lib")
    i = findfirst('.', name)
    return String(i === nothing ? name : name[1:prevind(name, i)])
end

function foreign_link_error(msg::String)
    println(stderr, "ERROR: ", msg)
    exit(1)
end

# The libraries of `refs` (foreign symbol references), each once
function libraries_of(refs)
    libs = Any[]
    for ref in refs
        any(lib -> lib === ref.library, libs) || push!(libs, ref.library)
    end
    return libs
end

# A reference, for messages
describe(ref) = "`$(ref.symbol)` (a `$(ref.kind)` in $(Base.Compiler.get_ci_mi(ref.ci)))"
first_reference(refs, @nospecialize(lib)) = refs[findfirst(ref -> ref.library === lib, refs)]

library_filename(@nospecialize(lib)) = library_file(lib).filename

# The libraries of `libs` that `spec` gives: `Pkg.name`, the library bound to `name` in the
# loaded package `Pkg`, or `name`, each library with that short name (see `short_library_name`)
function libraries_of_spec(libs::Vector{Any}, spec::String)
    pkgname, name = occursin('.', spec) ? split(spec, '.'; limit=2) : (nothing, spec)
    if pkgname !== nothing
        pkgid = Base.identify_package(String(pkgname))
        mod = pkgid === nothing ? nothing : get(Base.loaded_modules, pkgid, nothing)
        mod === nothing && foreign_link_error("`$spec`: the package $pkgname is not loaded")
        binding = Symbol(name)
        isdefined(mod, binding) && isconst(mod, binding) ||
            foreign_link_error("`$spec`: $pkgname has no constant `$name`")
        lib = getglobal(mod, binding)
        any(l -> l === lib, libs) ||
            foreign_link_error("`$spec`: the image calls no foreign symbol from this library")
        return Any[lib]
    end
    named = filter(lib -> library_filename(lib) !== nothing, libs)
    matches = filter(lib -> short_library_name(library_filename(lib)) == spec, named)
    if isempty(matches)
        known = sort!(unique!(String[short_library_name(library_filename(lib)) for lib in named]))
        foreign_link_error("`$spec`: the image calls no library with this name" *
                           (isempty(known) ? "" : " (it calls: $(join(known, ", ")))"))
    end
    files = unique!(String[library_filename(lib) for lib in matches])
    length(files) == 1 ||
        foreign_link_error("`$spec` is ambiguous: the image calls $(join(files, ", "))")
    return matches
end

# A library whose file is not known until it is opened can only be loaded lazily
linkable(@nospecialize(lib)) = lib === nothing || library_filename(lib) !== nothing

const LINK_MODES = ("static", "dynamic", "lazy")

# How each library of `refs` is linked, from `links` (pairs of a mode of `LINK_MODES` and a
# spec, or `"all"` for the libraries not given otherwise). With `trim`, each library loaded
# lazily must have a path that the trimmed image can compute.
function foreign_link_policy(refs, links::Vector{Pair{String,String}}; trim::Bool)
    libs = libraries_of(refs)
    default = "lazy"
    policy = LibraryLink[]
    for (mode, spec) in links
        mode in LINK_MODES || foreign_link_error("`$mode:$spec`: the mode is one of $(join(LINK_MODES, ", "))")
        if spec == "all"
            default = mode
            continue
        end
        for lib in libraries_of_spec(libs, spec)
            i = findfirst(link -> link.library === lib, policy)
            if i === nothing
                push!(policy, LibraryLink(lib, mode, spec))
            elseif policy[i].mode != mode
                foreign_link_error("`$spec` is linked both `$(policy[i].mode)` and `$mode`")
            end
        end
    end
    for lib in libs
        i = findfirst(link -> link.library === lib, policy)
        if i === nothing
            # under `all`, a library whose file is not known is loaded lazily
            push!(policy, LibraryLink(lib, linkable(lib) ? default : "lazy", "all"))
        elseif policy[i].mode != "lazy" && !linkable(lib)
            foreign_link_error("$(describe(first_reference(refs, lib))) cannot be linked natively: " *
                               "the file of its library is not known until it is opened")
        end
    end
    trim && check_lazy_libraries(refs, policy)
    return policy
end

# Under `--trim`, the image computes the path of a library loaded lazily with the overrides of
# `juliac-trim-base.jl`, so a path that they do not support would fail when it is opened
function check_lazy_libraries(refs, policy::Vector{LibraryLink})
    Libdl = Base.Libc.Libdl
    isdefined(Libdl, :_trim_path_unsupported) || return nothing
    for link in policy
        link.mode == "lazy" && link.library isa Libdl.LazyLibrary || continue
        reason = Libdl._trim_path_unsupported(getfield(link.library, :path))
        reason === nothing && continue
        foreign_link_error("$(describe(first_reference(refs, link.library))) cannot be loaded " *
                           "lazily under --trim: $reason. Link its library natively instead " *
                           "(`--link dynamic:<spec>` or `--link static:<spec>`).")
    end
    return nothing
end

link_mode(@nospecialize(lib), policy::Vector{LibraryLink}) =
    policy[findfirst(link -> link.library === lib, policy)].mode

# The references of `refs` linked natively, each with its mode (`:dynamic` or `:static`)
native_links(refs, policy::Vector{LibraryLink}) =
    [ref => Symbol(mode) for ref in refs for mode in (link_mode(ref.library, policy),) if mode != "lazy"]

json_or_null(x) = x === nothing ? "null" : escape_string_json(string(x))

location_root(file) = file.root === nothing ? "path" : file.root === :julia ? "julia" : "artifact"

# The foreign symbols of the image (each kind, symbol and library once), as JSON
function write_foreign_symbols(io::IO, refs, policy::Vector{LibraryLink})
    seen = Tuple{Symbol,Symbol,Any}[]
    for ref in refs
        any(s -> s[1] === ref.kind && s[2] === ref.symbol && s[3] === ref.library, seen) ||
            push!(seen, (ref.kind, ref.symbol, ref.library))
    end
    println(io, "[")
    for (i, (kind, symbol, lib)) in enumerate(seen)
        file = library_file(lib)
        print(io, "  {\"kind\": ", json_or_null(kind),
              ", \"symbol\": ", json_or_null(symbol),
              ", \"library\": ", json_or_null(lib isa String ? lib : nothing),
              ", \"filename\": ", json_or_null(file.filename),
              ", \"location\": ")
        if file.path === nothing
            print(io, "null")
        else
            print(io, "{\"root\": ", json_or_null(location_root(file)))
            file.root isa Base.SHA1 && print(io, ", \"artifact\": ", json_or_null(file.root))
            print(io, ", \"path\": ", json_or_null(file.path), "}")
        end
        print(io, ", \"link\": ", json_or_null(link_mode(lib, policy)), "}")
        println(io, i == length(seen) ? "" : ",")
    end
    println(io, "]")
    return nothing
end

toml_value(x::String) = escape_string_json(x)
toml_value(x::Vector{String}) = "[" * join(map(escape_string_json, x), ", ") * "]"

# The files of the libraries linked natively, for the link step (in TOML). A library linked
# static is the static library of its JLL product (see `jll_static_inputs!`).
function write_link_inputs(io::IO, policy::Vector{LibraryLink})
    inputs = Dict{String,Any}[]
    seen = Set{String}()
    for link in policy
        link.mode == "lazy" && continue
        link.library === nothing && continue # the linker's default libraries
        if link.mode == "static"
            jll_static_inputs!(inputs, seen, find_jll_product(link.library, link.spec)...)
            continue
        end
        file = library_file(link.library)
        input = Dict{String,Any}("name" => short_library_name(file.filename), "linkage" => "dynamic")
        if file.path !== nothing
            input["root"] = location_root(file)
            file.root isa Base.SHA1 && (input["artifact"] = string(file.root))
            input["path"] = file.path
        end
        push!(inputs, input)
    end
    for input in inputs
        println(io, "[[library]]")
        for (k, v) in sort!(collect(input); by = first)
            println(io, k, " = ", toml_value(v))
        end
        println(io)
    end
    return nothing
end

include(joinpath(@__DIR__, "juliac-jll-records.jl"))
