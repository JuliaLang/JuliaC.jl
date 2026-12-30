module HookTools

__juliac_trim__() = false

value() = __juliac_trim__() ? "trimmed" : "not trimmed"
value_at_exit() = "not set at exit"
extra_entrypoint() = nothing
function extension_value end

# filled in once the code of the program is known
mutable struct Placeholder
    value::String
end
const placeholder = Placeholder("not filled in")
@noinline hidden_by_invokelatest() = placeholder.value

mode() = get(ENV, "JULIAC_HOOK_MODE", "")

# logs a call of the hook in this package, or of the one in its extension
log_hook(name, ctx) = open(ENV["JULIAC_HOOK_LOG"], "a") do io
    println(io, name, " ", nameof(ctx.mod), " ", ctx.source, ctx.modified ? " modified" : "")
end

has_method(code, f, tt=()) = let m = which(f, tt)
    any(((ci, _),) -> Base.Compiler.get_ci_mi(ci).def === m, code)
end

@noinline function drop_finalizable(f)
    finalizer(f, Ref(0))
    return
end

# called when the program is loaded, to change it later
function setup()
    if mode() == "atexit"
        atexit(() -> @eval value_at_exit() = "SET_AT_EXIT")
    elseif mode() == "finalizer"
        drop_finalizable(_ -> @eval value_at_exit() = "SET_BY_A_FINALIZER")
    elseif mode() == "atexit_finalizer"
        obj = Ref(0)
        finalizer(_ -> @eval(value_at_exit() = "SET_BY_A_FINALIZER"), obj)
        atexit(() -> (obj = nothing))
    elseif mode() == "atexit_entrypoint"
        # this keeps the number of entry points
        atexit() do
            entrypoints = Base.Compiler._entrypoint_mis
            entrypoints[end] = first(entrypoints)
        end
    end
    return
end

function __juliac_finalize__(code, ctx)
    log_hook("HookTools", ctx)
    if mode() == "finalize_error"
        error("deliberate failure")
    elseif mode() == "finalize_method"
        @eval value() = "SET_WHEN_FINALIZING"
    elseif mode() == "finalize_entrypoint"
        Base.Experimental.entrypoint(extra_entrypoint, ())
    elseif mode() == "finalize_task"
        Timer(_ -> @eval(value() = "SET_BY_A_TASK"), 0.5)
    end
    __juliac_trim__() && error("hooks run before the flag is set")
    has_method(code, hidden_by_invokelatest) || error("missing target of `invokelatest`")
    # the process can load what the program can, from the same directory
    script = "using HookTools; print(HookTools.value(), ' ', pwd())"
    placeholder.value = "FILLED_IN: " * read(`$(ctx.julia) -e $script`, String)
    # finalizers don't run until the program has been written
    drop_finalizable(_ -> (placeholder.value = "SET_BY_A_FINALIZER"))
    GC.gc()
    return
end

end
