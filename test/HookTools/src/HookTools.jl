module HookTools

value() = "not set by the hook"
value_at_exit() = "not set at exit"
extra_entrypoint() = nothing

# filled in once the code of the program is known
mutable struct Placeholder
    value::String
end
const placeholder = Placeholder("not filled in")
@noinline hidden_by_invokelatest() = placeholder.value

const julia = Ref{Cmd}()

mode() = get(ENV, "JULIAC_HOOK_MODE", "")

# logs a call of the hook in this package, or of the one in its extension
log_hook(name, usermod) =
    open(io -> println(io, name, " ", nameof(usermod)), ENV["JULIAC_HOOK_LOG"], "a")

has_method(code, f, tt=()) = let m = which(f, tt)
    any(((ci, _),) -> Base.Compiler.get_ci_mi(ci).def === m, code)
end

@noinline function drop_finalizable(f)
    finalizer(f, Ref(0))
    return
end

function __juliac_prepare__(usermod)
    log_hook("HookTools:prepare", usermod)
    mode() == "prepare_error" && error("deliberate failure")
    julia[] = Base.julia_cmd(; cpu_target="native")
    if mode() == "entrypoint" # which doesn't define anything
        Base.Experimental.entrypoint(extra_entrypoint, ())
        return
    elseif mode() in ("late_load", "late_conflict")
        Base.require(Base.PkgId(Base.UUID("d6f4376e-aef5-505a-96c1-9c027394607a"), "Markdown"))
    end
    @eval value() = "SET_BY_THE_HOOK"
    if mode() == "atexit"
        atexit(() -> @eval value_at_exit() = "SET_AT_EXIT")
    elseif mode() == "finalizer"
        drop_finalizable(_ -> @eval value_at_exit() = "SET_BY_A_FINALIZER")
    elseif mode() == "prepare_finalizer"
        drop_finalizable(_ -> @eval value_at_exit() = "SET_BY_A_FINALIZER")
        GC.gc()
    elseif mode() == "atexit_finalizer"
        obj = Ref(0)
        finalizer(_ -> @eval(value_at_exit() = "SET_BY_A_FINALIZER"), obj)
        atexit(() -> (obj = nothing))
    end
    return
end

function __juliac_finalize__(code, usermod)
    log_hook("HookTools:finalize", usermod)
    if mode() == "finalize_error"
        error("deliberate failure")
    elseif mode() == "finalize_method"
        @eval value() = "SET_WHEN_FINALIZING"
    elseif mode() == "finalize_entrypoint"
        Base.Experimental.entrypoint(extra_entrypoint, ())
    elseif mode() == "finalize_task"
        Timer(_ -> @eval(value() = "SET_BY_A_TASK"), 0.5)
    elseif mode() == "entrypoint"
        has_method(code, extra_entrypoint) || error("missing entry point")
    end
    has_method(code, hidden_by_invokelatest) || error("missing target of `invokelatest`")
    placeholder.value = read(`$(julia[]) --startup-file=no -e 'print("FILLED_IN")'`, String)
    # finalizers don't run until the program has been written
    drop_finalizable(_ -> (placeholder.value = "SET_BY_A_FINALIZER"))
    GC.gc()
    return
end

end
