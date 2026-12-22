module HookToolsExt
using HookTools, Mmap
const passes = Ref(0)
function __collect_hook__(code)
    @assert HookTools.passes[] > passes[]
    passes[] += 1
    false
end
end
