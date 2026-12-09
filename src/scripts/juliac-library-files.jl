# This file is a part of Julia. License is MIT: https://julialang.org/license

# What is known of the file of a library without opening it

using Base.Libc.Libdl: LazyLibrary, LazyLibraryPath

# the first piece of a path in Julia's private library directory (its type was renamed from
# `SysBindirGetter` to `PrivateShlibdirGetter`)
const PRIVATE_SHLIBDIR_GETTER = isdefined(Base.Libc.Libdl, :BundledLazyLibraryPath) ?
    typeof(first(Base.Libc.Libdl.BundledLazyLibraryPath("").pieces)) : Union{}

# the artifact directory of a JLL (a path piece of `LazyJLLWrappers`, if it is loaded)
const LAZY_JLL_WRAPPERS = Base.PkgId(Base.UUID("21706172-204c-4d4f-5420-656854206f44"), "LazyJLLWrappers")
function is_artifact_dir(@nospecialize(x))
    wrappers = get(Base.loaded_modules, LAZY_JLL_WRAPPERS, nothing)
    return wrappers !== nothing && x isa getfield(wrappers, :LazyArtifactDir)
end

# The constant pieces of the path of a `LazyLibrary`, or `nothing`
function lazy_library_pieces(@nospecialize(library))
    library isa LazyLibrary || return nothing
    path = getfield(library, :path) # const
    path isa Union{String,Symbol} && return (path,)
    path isa LazyLibraryPath || return nothing
    return getfield(path, :pieces)
end

# The file of `library` (a library object, a name as a `String`, or `nothing`), from its
# immutable fields only, so that nothing runs: `filename` is the file's name, or `nothing`.
# `path` is relative to the artifact with tree hash `root` (a `Base.SHA1`), to Julia's
# private library directory if `root === :julia`, or used as given if `root === nothing`.
# `path` is `nothing` if it is not known.
function library_file(@nospecialize(library))
    unknown = (; filename = nothing, path = nothing, root = nothing)
    library isa Symbol && (library = String(library))
    library isa String && return (; filename = basename(library), path = library, root = nothing)
    pieces = lazy_library_pieces(library)
    (pieces === nothing || isempty(pieces)) && return unknown
    last_piece = pieces[end]
    filename = last_piece isa Union{String,Symbol} ? basename(String(last_piece)) : nothing
    root = pieces[1]
    root = root isa PRIVATE_SHLIBDIR_GETTER ? :julia :
           is_artifact_dir(root) ? getfield(root, :artifact_hash) : nothing
    subpath = root === nothing ? pieces : Base.tail(pieces)
    (isempty(subpath) || !all(piece -> piece isa Union{String,Symbol}, subpath)) &&
        return (; filename, path = nothing, root = nothing)
    return (; filename, path = joinpath(String[String(piece) for piece in subpath]...), root)
end
