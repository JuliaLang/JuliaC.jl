module HookTools
const passes = Ref(0)
const alias_passes = Ref(0)
alias_hook(code) = (alias_passes[] += 1; false)
function __collect_hook__(code)
    passes[] += 1
    false
end
function named_hook(code)
    @assert passes[] > 0
    open(io -> println(io, "named package hook"), ENV["JULIAC_HOOK_TEST_FILE"], "a")
    false
end
end
