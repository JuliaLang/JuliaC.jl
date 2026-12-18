# Find the shared libraries that a trimmed image may load

# A module, as the names could clash with those of the user's script in `Main`
module JuliaCUsedLibraries

using Base.Libc.Libdl: Libdl, LazyLibrary

# The names that `path` may have without a version and extension, like `libfoo` for
# `/path/to/libfoo.so.1`. Without an extension, the last part of `libfoo-5` may be a version.
function library_names(path::AbstractString)
    file = basename(path)
    names = String[file]
    for name in (file, string(file, '.', Libdl.dlext))
        try
            push!(names, first(Base.BinaryPlatforms.parse_dl_name_version(name)))
        catch e
            e isa ArgumentError || rethrow()
        end
    end
    return unique!(names)
end
library_names(lib::LazyLibrary) = library_names(string(lib.path))
library_names(lib::Symbol) = library_names(string(lib))

function lazy_libraries(mod::Module)
    consts = Any[getglobal(mod, name) for name in names(mod; all = true)
                 if isdefined(mod, name) && isconst(mod, name)]
    return filter!(lib -> lib isa LazyLibrary, consts)
end

# A `ccall` can also name one of these libraries, and then needs the same dependencies
const libraries_by_name = Dict{String,Any}(
    name => lib for (pkg, mod) in Base.loaded_modules if endswith(pkg.name, "_jll")
    for lib in lazy_libraries(mod) for name in library_names(lib))

is_libdl(mi::Core.MethodInstance) = mi.def isa Method && mi.def.module === Libdl
is_callback(mi::Core.MethodInstance) =
    mi.def isa Method && Base.unwrap_unionall(mi.specTypes).parameters[1] <: Core.LazyLibraryCallback

# JLLs outside the standard library, which refer to the libraries of their own artifacts by
# paths made at run time. Found now, as writing the image forgets where packages are.
const artifact_jlls = Base.IdSet{Module}()
for mod in values(Base.loaded_modules)
    dir = pkgdir(mod)
    if endswith(String(nameof(mod)), "_jll") && dir !== nothing && !startswith(dir, Sys.STDLIB)
        push!(artifact_jlls, mod)
    end
end
is_artifact_jll(mi::Core.MethodInstance) = mi.def isa Method && mi.def.module in artifact_jlls

function is_artifact_library(lib, src::Core.CodeInfo)
    lib isa Core.SSAValue && (lib = src.code[lib.id])
    lib isa Core.BindingPartition && (lib = Base.partition_owner(lib).globalref)
    return lib isa GlobalRef && Base.binding_module(lib.mod, lib.name) in artifact_jlls
end

const LibraryName = Union{LazyLibrary,AbstractString,Symbol}

# Add the libraries among the types of the arguments to `libs`. Return whether all are known.
function add_constants!(libs::Vector{Any}, types)
    for type in types
        if type isa Core.Const
            val = type.val
            val isa AbstractVector && (append!(libs, filter(x -> x isa LibraryName, val)); continue)
            val isa LibraryName && push!(libs, val)
        elseif Base.Compiler.widenconst(type) <: Union{LibraryName,AbstractVector{<:AbstractString}}
            return false
        end
    end
    return true
end

"""
    used_libraries(code) -> Union{Set{Any},Nothing}

The libraries that `code`, from `Compiler.collect_and_infer_code`, may load by a `ccall`,
`cglobal` or a function of Libdl, or `nothing` if they can't be determined.
"""
function used_libraries(code)
    C = Base.Compiler
    callers = IdDict{Any,Vector{Any}}() # of each method instance
    uses = IdDict{Any,Vector{Any}}()    # libraries that each method instance refers to
    registered = IdDict{Any,Vector{Any}}() # dependencies added to each library at startup
    dynamic_callees = Base.IdSet{Any}() # types of functions that may be called in other ways
    for i in 1:length(code.codeinfos)-1
        ci, src = code.codeinfos[i], code.codeinfos[i+1]
        ci isa Core.CodeInstance && src isa Core.CodeInfo || continue
        mi = C.get_ci_mi(ci)
        sptypes = C.sptypes_from_meth_instance(mi)
        argtypes(args) = Any[C.argextype(arg, src, sptypes) for arg in args]
        mi_uses = get!(Vector{Any}, uses, mi)
        for stmt in src.code
            Meta.isexpr(stmt, :(=)) && (stmt = stmt.args[2])
            if Meta.isexpr(stmt, (:foreigncall, :foreignglobal))
                spec = stmt.args[1]
                spec = Meta.isexpr(spec, :tuple) ? spec.args : spec
                if spec isa Union{Tuple,Vector{Any}} && length(spec) >= 2
                    add_constants!(mi_uses, argtypes(Any[spec[2]])) ||
                        is_artifact_library(spec[2], src) || return nothing
                end
                func = spec isa Union{Tuple,Vector{Any}} ? first(spec) : spec
                func isa QuoteNode && (func = func.value)
                # what `dlopen` of a name is inlined to
                if func === :jl_load_dynamic_library && !is_libdl(mi)
                    add_constants!(mi_uses, argtypes(stmt.args[6:end])) ||
                        is_artifact_jll(mi) || return nothing
                end
            elseif Meta.isexpr(stmt, (:invoke, :invoke_modify))
                callee = stmt.args[1]
                callee isa Core.CodeInstance && (callee = C.get_ci_mi(callee))
                callee isa Core.MethodInstance || return nothing
                push!(get!(Vector{Any}, callers, callee), mi)
                is_libdl(callee) && !is_libdl(mi) || continue
                libs = Any[]
                add_constants!(libs, argtypes(stmt.args[3:end])) ||
                    is_artifact_jll(mi) || return nothing
                if callee.def.name === :add_dependency!
                    length(libs) == 2 || return nothing
                    push!(get!(Vector{Any}, registered, libs[1]), libs[2])
                else
                    append!(mi_uses, libs)
                end
            elseif Meta.isexpr(stmt, :cfunction)
                push!(dynamic_callees, C.widenconst(only(argtypes(stmt.args[2:2]))))
            elseif Meta.isexpr(stmt, :call) && length(stmt.args) >= 3
                func, arg = argtypes(stmt.args[1:2])
                C.widenconst(func) === typeof(Core.finalizer) && push!(dynamic_callees, C.widenconst(arg))
            end
        end
    end

    # Callbacks are compiled even if their library is never loaded, and Libdl may call any of
    # them. Leave out what only those two reach, unless a library with a callback is used.
    callback_only = Base.IdSet{Any}()
    for mi in keys(uses)
        (is_libdl(mi) || is_callback(mi)) && push!(callback_only, mi)
    end
    function may_have_other_callers(mi)
        mi in C._entrypoint_mis && return true
        return mi.def isa Method && Base.unwrap_unionall(mi.specTypes).parameters[1] in dynamic_callees
    end
    changed = true
    while changed
        changed = false
        for mi in keys(uses)
            mi in callback_only && continue
            mi_callers = get(callers, mi, nothing)
            if mi_callers !== nothing && all(in(callback_only), mi_callers) && !may_have_other_callers(mi)
                push!(callback_only, mi)
                changed = true
            end
        end
    end

    libs = Set{Any}()
    function add_library!(lib)
        lib in libs && return
        push!(libs, lib)
        if lib isa LazyLibrary
            foreach(add_library!, lib.dependencies())
            foreach(add_library!, get(Vector{Any}, registered, lib))
        else
            for name in library_names(lib)
                haskey(libraries_by_name, name) && add_library!(libraries_by_name[name])
            end
        end
    end
    for (mi, mi_uses) in uses
        mi in callback_only || foreach(add_library!, mi_uses)
    end
    if any(lib -> lib isa LazyLibrary && lib.on_load_callback !== nothing, libs)
        for mi in callback_only
            foreach(add_library!, uses[mi])
        end
    end
    return libs
end

# Writes no file if the libraries can't be determined
function write_used_libraries(path::String, code)
    libs = used_libraries(code)
    libs === nothing && return
    names = String[name for lib in libs for name in library_names(lib)]
    write(path, join(sort!(unique!(names)), '\n'))
    return
end

end # module JuliaCUsedLibraries
