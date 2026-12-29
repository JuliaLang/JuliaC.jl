module SpecializedMethods
# more specific methods for functions that JuliaC patches
struct Tag end
Base.show(io::IO, ::Type{Tag}) = print(io, "custom type name")
struct Three <: AbstractVector{Int} end
Base.size(::Three) = (3,)
Base.getindex(::Three, i::Int) = i
Base.mapreduce(f::F, op::O, ::Three; kw...) where {F,O} = 1000
Base.issorted(::Three; kw...) = false
Base.mapreduce_empty(::typeof(identity), ::typeof(max), ::Type{Float64}) = -1.0
@noinline shown(T::Type) = sprint(show, T)
function (@main)(args::Vector{String})
    println(Core.stdout, "show: ", shown(Tag), " ", shown(Int), " ", sprint(print, Tag), " ", shown(Vector{Tag}))
    println(Core.stdout, "mapreduce: ", mapreduce(abs, +, Three()), " ", mapreduce(abs, +, [1, 2, 3]), " ", sum(Three()))
    println(Core.stdout, "issorted: ", issorted(Three()), " ", issorted([1, 2, 3]))
    println(Core.stdout, "invokelatest: ", Base.invokelatest(+, length(args), 2), " ", invokelatest(string, 3; base = 2))
    println(Core.stdout, "maximum: ", maximum(Float64[]), " ", maximum([1.0, 2.0]))
    return 0
end
end
