function @main(ARGS)
    opts = Base.JLOptions()
    println(Core.stdout, "handle_signals=", opts.handle_signals)
    println(Core.stdout, "nthreads=", opts.nthreads)
    println(Core.stdout, "nthreadpools=", opts.nthreadpools)
    println(Core.stdout, "nmarkthreads=", opts.nmarkthreads)
    println(Core.stdout, "heap_size_hint=", opts.heap_size_hint)
    @static if VERSION >= v"1.13.0-DEV"
        println(Core.stdout, "heap_target_increment=", opts.heap_target_increment)
        println(Core.stdout, "hard_heap_limit=", opts.hard_heap_limit)
    end
    return 0
end
