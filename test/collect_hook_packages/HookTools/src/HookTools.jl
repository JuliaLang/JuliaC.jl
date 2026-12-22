module HookTools
const passes = Ref(0)
named_data() = ""
function __collect_hook__(code)
    passes[] += 1
    false
end
function named_hook(code)
    @assert passes[] > 0
    @eval named_data() = "named package hook"
    false
end
end
