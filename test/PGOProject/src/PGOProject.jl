module PGOProject

# Code that breaks if LLVM inlines one Julia function into another but keeps what Julia tells
# it about memory

# Passes a tuple by reference from the stack, and reads it at indices only known at run time
function sum_tables(n::Int)
    s = 0
    for i in 1:n
        s += lookup((i, 2i, 3i, 5i, 7i, 11i, 13i, 17i), i)
    end
    return s
end
function lookup(table::NTuple{8,Int}, n::Int)
    s = 0
    for i in 1:(n % 10 + 1)
        s += @inbounds(table[(i * n) % 8 + 1]) % (i + 3) + n % (i + 1) - s % (n + i) + (n << 2) % (i + 5)
    end
    return s
end

mutable struct Context
    const enabled::Bool
    const parent::Union{Nothing,Context}
    count::Int
end
const last_context = Ref{Union{Nothing,Context}}(nothing)

# Reads constant fields of an object that the caller has just allocated
function visit(ctx::Context, n::Int)
    ctx.enabled || return -1
    for i in 1:n
        ctx.count += (i * n) % (i + 3) + n % (i + 1) - ctx.count % (n + i) + (n << 2) % (i + 5)
        last_context[] = ctx
    end
    return ctx.count + (ctx.parent === nothing ? 1 : 2)
end
function visit_contexts(n::Int)
    s = 0
    for i in 1:n
        ctx = Context(i % 5 != 0, i % 3 == 0 ? nothing : Context(true, nothing, i), 2i)
        last_context[] = ctx
        s += visit(ctx, i % 10)
    end
    return s
end

function checked_sum(n::Int)
    s = 0
    for i in 1:n
        try
            s += check(i)
        catch
            s -= 1
        end
    end
    return s
end
check(i::Int) = i % 7 == 0 ? throw(ArgumentError("multiple of 7")) : i

mutable struct Node
    next::Any
    other::Any
end
mutable struct Leaf
    val::Int
end

# Only the GC frame refers to `x` while `y` is allocated. LLVM may not remove that reference
# when it inlines this.
function allocate(i::Int)
    x = Memory{Int}(undef, 50_000)
    @inbounds x[1] = i
    y = Leaf(i)
    return (x, y)
end
@noinline function make_node(i::Int)
    node = Node(nothing, nothing)
    node.next, node.other = @noinline allocate(i)
    return node
end
function count_intact(n::Int)
    s = 0
    for i in 1:n
        x = make_node(i).next
        s += x isa Memory{Int} && length(x) == 50_000 && @inbounds(x[1]) == i
    end
    return s
end

run(n::Int) = (sum_tables(n), visit_contexts(n), checked_sum(n), count_intact(n))

# test/c/ctest.c calls this with 41 and expects 42
Base.@ccallable function jc_add_one(x::Cint)::Cint
    return x + Cint(sum_tables(Int(x)) == 578)
end

function @main(args::Vector{String})
    a, b, c, d = run(parse(Int, args[1]))
    println(Core.stdout, a, " ", b, " ", c, " ", d)
    return 0
end

end
