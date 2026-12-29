# This file is a part of Julia. License is MIT: https://julialang.org/license

# Inference for `--trim`, with the patches from `juliac-trim-base.jl` as overlay methods. Unlike
# overwriting the methods of Base, this keeps the inferred code of Base valid, both the code used
# by this process and the trimmed code cached in the image of this package (see `workload.jl`).

const CC = Base.Compiler
using Core: CodeInfo, CodeInstance, MethodInstance

Base.Experimental.@MethodTable TRIM_METHODS

"The world from before the program is loaded, set by the build script"
const load_world = Ref{UInt}(0)

## Loading the patches ##

module Patches
using ..JuliaCBuild: TRIM_METHODS

is_definition(@nospecialize(ex)) = Base.is_function_def(Base.unwrap_macrocalls(ex))
statements(@nospecialize(ex)) = Meta.isexpr(ex, :block) ? ex.args : Any[ex]

function defined_name(@nospecialize(def))
    sig = Base.unwrap_macrocalls(def).args[1]
    while Meta.isexpr(sig, (:where, :(::)))
        sig = sig.args[1]
    end
    return sig.args[1]
end

substitute(@nospecialize(ex), _) = ex
substitute(ex::Symbol, helpers) = get(helpers, ex, ex)
substitute(ex::Expr, helpers) = Expr(ex.head, Any[substitute(a, helpers) for a in ex.args]...)

# The functions that patches add to a module. That module is closed, so they are defined here.
const HELPERS = Dict{Module,Dict{Symbol,Expr}}()

"Define the methods in `ex`, written as if they were evaluated in `mod`, as overlays"
function overlay(mod::Module, @nospecialize(ex))
    defs = filter(x -> !(x isa LineNumberNode), statements(ex))
    all(is_definition, defs) || error("a patch to $mod can only contain methods")
    helpers = get!(Dict{Symbol,Expr}, HELPERS, mod)
    for def in defs
        name = defined_name(def)
        name isa Symbol && !isdefined(mod, name) && !haskey(helpers, name) || continue
        Core.eval(@__MODULE__, :(function $name end))
        helpers[name] = Expr(:., @__MODULE__, QuoteNode(name))
    end
    for def in defs
        name = defined_name(def)
        def = substitute(def, helpers)
        if !haskey(helpers, name)
            Base.Experimental.overlay_def!(TRIM_METHODS, Base.unwrap_macrocalls(def))
            # still allow calls of the original methods to be constant folded
            Base.pushmeta!(def, Base.form_purity_expr(Base.EffectsOverride(; consistent_overlay = true)))
        end
        # resolve the names in `mod`
        Core.eval(@__MODULE__, Expr(Symbol("hygienic-scope"), def, mod, LineNumberNode(0)))
    end
end

macro patch(mod, ex)
    return Expr(:call, overlay, esc(mod), esc(Expr(:quote, ex)))
end

const path = joinpath(@__DIR__, "..", "..", "juliac-trim-base.jl")
include_dependency(path)
include(path)
end # module Patches

const PATCHES = collect(Method, Base.MethodList(TRIM_METHODS))

## Method lookup ##

"""
The methods of Base with those in `TRIM_METHODS` added, or replaced if the signature is the same.
`Compiler.OverlayMethodTable` differs in that it ignores methods (e.g. from the program) that are
more specific than an overlay.
"""
struct TrimMethodTable <: CC.MethodTableView
    world::UInt
end
CC.isoverlayed(::TrimMethodTable) = true

same_signature(a::Method, b::Method) = a.sig == b.sig
more_specific(a::Method, b::Method) = Base.morespecific(a.sig, b.sig)

function CC.findall(@nospecialize(sig::Type), table::TrimMethodTable;
                    limit::Int=-1, include_ambiguous::Bool=false)
    patches = CC._findall(sig, TRIM_METHODS, table.world, limit, include_ambiguous)
    patches === nothing && return nothing
    others = CC._findall(sig, nothing, table.world, limit, include_ambiguous)
    others === nothing && return nothing
    worlds = CC.intersect(patches.valid_worlds, others.valid_worlds)
    isempty(patches.matches) && return CC.MethodLookupResult(others.matches, worlds, others.ambig)
    # both are sorted by specificity already
    matches = copy(patches.matches)
    for match in others.matches
        match = match::Core.MethodMatch
        any(m -> same_signature(m.method, match.method), patches.matches) && continue
        i = findfirst(m -> more_specific(match.method, m.method), matches)
        insert!(matches, something(i, length(matches) + 1), match)
    end
    # drop the methods that a more specific one always wins against
    covering = filter(m -> m.fully_covers, matches)
    filter!(m -> !any(c -> c !== m && more_specific(c.method, m.method), covering), matches)
    limit >= 0 && length(matches) > limit && return nothing
    return CC.MethodLookupResult(matches, worlds, patches.ambig | others.ambig)
end

function CC.findsup(@nospecialize(sig::Type), table::TrimMethodTable)
    patch, patch_worlds = CC._findsup(sig, TRIM_METHODS, table.world)
    other, other_worlds = CC._findsup(sig, nothing, table.world)
    use_other = patch === nothing || (other !== nothing &&
        !same_signature(patch.method, other.method) && more_specific(other.method, patch.method))
    return use_other ? other : patch, CC.intersect(patch_worlds, other_worlds)
end

"""
Invalidate the cached code that calls a patch where the program has since defined a more specific
method. Julia does not do this, since it does not see the patches as part of Base's functions.
"""
function invalidate_for_new_methods()
    world = Base.get_world_counter()
    for patch in PATCHES
        matches = Base._methods_by_ftype(patch.sig, -1, world)
        matches === nothing && continue
        for match in matches
            new = (match::Core.MethodMatch).method
            new.primary_world > load_world[] || continue
            for mi in Base.specializations(patch)
                isdefined(mi, :backedges) || continue
                typeintersect(mi.specTypes, new.sig) === Union{} && continue
                for caller in copy(mi.backedges)
                    caller isa CodeInstance &&
                        ccall(:jl_invalidate_code_instance, Cvoid, (Any, UInt), caller, world)
                end
            end
        end
    end
end

## Inference ##

struct TrimCacheOwner end

struct TrimInterpreter <: CC.AbstractInterpreter
    world::UInt
    method_table::CC.CachedMethodTable{TrimMethodTable}
    inf_cache::CC.InferenceCache
    codegen::IdDict{CodeInstance,CodeInfo}
    inf_params::CC.InferenceParams
    opt_params::CC.OptimizationParams
end
TrimInterpreter(world::UInt, codegen::IdDict{CodeInstance,CodeInfo}) =
    TrimInterpreter(world, CC.CachedMethodTable(TrimMethodTable(world)), CC.InferenceCache(), codegen,
                    CC.InferenceParams(; force_enable_inference = true), CC.OptimizationParams())
CC.InferenceParams(interp::TrimInterpreter) = interp.inf_params
CC.OptimizationParams(interp::TrimInterpreter) = interp.opt_params
CC.get_inference_world(interp::TrimInterpreter) = interp.world
CC.get_inference_cache(interp::TrimInterpreter) = interp.inf_cache
CC.cache_owner(::TrimInterpreter) = TrimCacheOwner()
CC.method_table(interp::TrimInterpreter) = interp.method_table
CC.codegen_cache(interp::TrimInterpreter) = interp.codegen
CC.may_discard_trees(::TrimInterpreter) = false

# There are no newer worlds in a trimmed program
invokelatest_trimmed(f, args...; kwargs...) = f(args...; kwargs...)

function global_value(world::UInt, mod::Module, name::Symbol)
    Base.invoke_in_world(world, isdefined, mod, name) || return nothing
    return Base.invoke_in_world(world, getglobal, mod, name)
end

"Whether `ex` in `src` is `invokelatest` or `Mod.invokelatest`"
function is_invokelatest(src::CodeInfo, @nospecialize(ex), world::UInt)
    if Meta.isexpr(ex, :call, 3) && ex.args[3] == QuoteNode(:invokelatest)
        mod = ex.args[2]
        mod isa Core.SSAValue && (mod = src.code[mod.id])
        mod isa GlobalRef && (mod = global_value(world, mod.mod, mod.name))
        return mod isa Module && global_value(world, mod, :invokelatest) === Core.invokelatest
    end
    return ex isa GlobalRef && ex.name === :invokelatest &&
        global_value(world, ex.mod, ex.name) === Core.invokelatest
end

function CC.InferenceState(result::CC.InferenceResult, cache_mode::UInt8, interp::TrimInterpreter)
    src = CC.retrieve_code_info(result.linfo, interp.world)
    src === nothing && return nothing
    CC.maybe_validate_code(result.linfo, src, "lowered")
    for (i, stmt) in enumerate(src.code)
        if is_invokelatest(src, stmt, interp.world)
            src.code[i] = QuoteNode(invokelatest_trimmed)
        elseif stmt isa Expr
            for (j, arg) in enumerate(stmt.args)
                is_invokelatest(src, arg, interp.world) && (stmt.args[j] = invokelatest_trimmed)
            end
        end
    end
    return CC.InferenceState(result, src, cache_mode, interp)
end

"`Compiler.typeinf_ext_toplevel` for the `TrimInterpreter`"
function infer_trimmed(roots::Vector{Any}, callbacks::Vector{Any})
    codegen = IdDict{CodeInstance,CodeInfo}()
    world = Base.get_world_counter()
    emitted = CC.IdSet{CodeInstance}()
    invokelatest_queue = CC.CompilationQueue(; interp = TrimInterpreter(world, codegen))
    workqueue = CC.CompilationQueue(; interp = TrimInterpreter(world, codegen))
    codeinfos = Any[]
    compile!(queue) = CC.compile!(codeinfos, queue; invokelatest_queue, external_linkage = false,
                                  trim = true, emitted)
    append!(workqueue, roots)
    compile!(workqueue)
    compile!(invokelatest_queue)
    # the code that only the callbacks reach has to be known
    first_callback = length(codeinfos) + 1
    append!(invokelatest_queue, callbacks)
    compile!(invokelatest_queue)
    callback_cis = CC.IdSet{CodeInstance}()
    for item in @view codeinfos[first_callback:end]
        item isa CodeInstance && push!(callback_cis, item)
    end
    return codeinfos, callback_cis
end

"`Compiler.collect_and_infer_code` for the `TrimInterpreter`"
function collect_and_infer_trimmed()
    latest = Base.get_world_counter()
    modules = ccall(:jl_image_init_order, Any, (Any,), ccall(:jl_image_worklist, Any, ()))
    for mod in modules::Vector{Any}
        Base.invoke_in_world(latest, isdefined, mod, :__init__) || continue
        ccall(:jl_get_module_compile, Cint, (Any,), mod) == Base.JL_OPTIONS_COMPILE_OFF && continue
        init = Base.invoke_in_world(latest, getglobal, mod, :__init__)
        CC.add_entrypoint(Tuple{Core.Typeof(init)})
    end
    roots = Any[]
    ccallable_names = IdDict{Symbol,Method}()
    for mi in CC._entrypoint_mis
        push!(roots, mi)
        CC.enqueue_ccallable!(roots, ccallable_names, mi.def::Method)
    end
    callbacks = Any[]
    matches = CC._compileable_methods(CC.InternalMethodTable(latest), Core.LazyLibraryCallback)
    if matches !== nothing
        for match in matches
            match.second === nothing || push!(callbacks, match.second)
        end
    end

    # The program may have invalidated the code of the interpreter
    codeinfos, callback_cis = Base.invoke_in_world(load_world[], infer_trimmed, roots, callbacks)

    # Only emit each ccallable once
    seen = Base.IdSet{Any}()
    filter!(codeinfos) do item
        item isa Core.SimpleVector || return true
        item in seen && return false
        push!(seen, item)
        return true
    end
    cis = unique!(objectid, Any[item for item in codeinfos if item isa CodeInstance])
    foreach(set_trim_owner, cis)
    return CC.ImageCode(codeinfos, cis, Any[], false, callback_cis)
end

# The verifier and the runtime expect the code of a trimmed image to have the owner `:trim`. That
# cannot be used for inference, since Julia does not preserve that owner in package images.
function set_trim_owner(ci::CodeInstance)
    offset = fieldoffset(CodeInstance, Base.fieldindex(CodeInstance, :owner))
    # `:trim` is a symbol, so this needs no write barrier
    GC.@preserve ci unsafe_store!(Ptr{Ptr{Cvoid}}(pointer_from_objref(ci) + offset),
                                  pointer_from_objref(:trim))
    return nothing
end
