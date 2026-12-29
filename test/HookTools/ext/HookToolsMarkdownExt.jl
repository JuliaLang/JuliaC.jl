module HookToolsMarkdownExt

using HookTools, Markdown

other_value() = 1

function __juliac_prepare__(usermod)
    HookTools.log_hook("HookToolsMarkdownExt:prepare", usermod)
    HookTools.mode() in ("conflict", "late_conflict") && @eval other_value() = 2
    return
end

__juliac_finalize__(code, usermod) = HookTools.log_hook("HookToolsMarkdownExt:finalize", usermod)

end
