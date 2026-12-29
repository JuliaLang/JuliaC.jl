# This file is a part of Julia. License is MIT: https://julialang.org/license

# Infers code that most programs use while this package is precompiled, to cache the result

module Workload
function strings(io, a::Vector{String}, n::Int, x::Float64)
    println(io, "a ", n, " ", x, " ", a[1]); println(io, string(n, ": ", x, a[1])); print(io, 'c', n)
    s = join(a, ","); p = split(s, ','); q = replace(s, "a" => "b"); t = strip(uppercase(s) * lowercase(q))
    println(io, t, length(p), parse(Int, "1") + n, parse(Float64, "1.5") + x, startswith(s, "a"), occursin("b", s))
end
function colls(io, n::Int)
    d = Dict{String,Int}(); for k in 1:n; key = string("k", k % 3); d[key] = get(d, key, 0) + k; end
    ks = sort!(collect(keys(d))); filter!(x -> length(x) > 1, ks)
    v = sort(rand(n)); m = map(x -> x^2, v); e = Dict{Int,Int}(1 => n); st = Set([1, 2])
    println(io, join(ks, ","), sum(values(d)), sum(v), prod(v), maximum(m), minimum(m), haskey(e, 1), 2 in st, length(ks))
end
function files(io, f::String)
    try
        open(g -> write(g, "x"), f, "w"); s = read(f, String); for l in eachline(f); println(io, l); end
        isfile(f) && rm(f); println(io, joinpath("a", f), get(ENV, "A", ""), s)
    catch e
        println(io, "err")
    end
end
function main(a::Vector{String})
    strings(Core.stdout, a, 1, 2.0); colls(Core.stdout, 3); files(Core.stdout, a[1]); strings(stdout, a, 1, 2.0)
    return 0
end
end

let roots = Any[]
    set_max_args()
    world = Base.get_world_counter()
    for sig in Any[
            Tuple{typeof(Workload.main),Vector{String}}, Tuple{typeof(Base.task_done_hook),Task},
            Tuple{typeof(Base.wait)}, Tuple{typeof(Base.trypoptask),Base.StickyWorkqueue},
            Tuple{typeof(Base.checktaskempty)}, Tuple{typeof(Base.__init__)},
        ]
        mi = ccall(:jl_get_compile_hint_specialization, Any, (Any, Csize_t), sig, world)
        mi === nothing || push!(roots, mi)
    end
    infer_trimmed(roots, Any[])
end
