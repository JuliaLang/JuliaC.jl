module HookToolsMarkdownExt

using HookTools, Markdown

# an extension has a flag and a hook of its own
__juliac_trim__() = false
HookTools.extension_value(::Markdown.MD) = __juliac_trim__() ? "trimmed" : "not trimmed"

__juliac_finalize__(code, ctx) = HookTools.log_hook("HookToolsMarkdownExt", ctx)

end
