module PrebuiltDemo

square(x) = x * x
cube(x) = x * x * x
Base.@noinline prebuilt(f::F, ::Type{T}) where {F,T} = error("prebuilt data was not collected")

# Keeping discovery state here avoids recompiling the same specialization on later passes.
const built = Set{Tuple{Any,Any}}()
hook_only_helper() = "HOOK_ONLY_PAYLOAD_should_be_trimmed"
function __collect_hook__(code)
    @assert !isempty(hook_only_helper())
    targets = Tuple{Any,Any}[]
    for ci in code.codeinfos
        ci isa Core.CodeInstance || continue
        mi = ci.def
        mi.def.module === PrebuiltDemo && mi.def.name === :prebuilt || continue
        sig = mi.specTypes
        F, TT = sig.parameters[2:3]
        Base.issingletontype(F) && TT isa Core.TypeEgal || continue
        argtypes = Base.type_parameter(TT)
        isconcretetype(argtypes) || continue
        f = F.instance
        key = (f, argtypes)
        key in built || key in targets || push!(targets, key)
    end
    isempty(targets) && return false
    # A GPU compiler would produce device code here instead of host assembly text.
    # A separate runtime keeps compiler initialization out of the final library;
    # batching targets amortizes that initialization without changing discovery.
    requests = join(["(PrebuiltDemo.$(nameof(f)), $T)" for (f, T) in targets], ", ")
    script = """
        using PrebuiltDemo, InteractiveUtils
        for (f, T) in [$requests]
            data = sprint(io -> code_native(io, f, T; debuginfo=:none))
            write(stdout, UInt64(sizeof(data)))
            write(stdout, data)
        end
        """
    images = IOBuffer(read(`$(Base.julia_cmd()) -C native --startup-file=no --project=$(Base.active_project()) -e $script`))
    for (f, T) in targets
        data = String(read(images, read(images, UInt64)))
        @eval prebuilt(::typeof($f), ::Type{$T}) = $data
        push!(built, (f, T))
    end
    return true
end

end
