module HookTools

const passes = Ref(0)
value() = "not set by the hook"

# adds a method in the first pass and asks for a second one; logs each pass
function __collect_hook__(code)
    passes[] += 1
    open(io -> println(io, passes[]), ENV["JULIAC_HOOK_LOG"], "a")
    passes[] == 1 && @eval value() = "SET_BY_THE_HOOK"
    return passes[] == 1
end

end
