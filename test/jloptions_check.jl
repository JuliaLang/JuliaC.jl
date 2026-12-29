function @main(ARGS)
    opts = Base.JLOptions()
    println(Core.stdout, "handle_signals=", opts.handle_signals)
    println(Core.stdout, "nthreads=", opts.nthreads)
    println(Core.stdout, "nthreadpools=", opts.nthreadpools)
    println(Core.stdout, "nmarkthreads=", opts.nmarkthreads)
    println(Core.stdout, "heap_size_hint=", opts.heap_size_hint)
    @static if hasfield(Base.JLOptions, :heap_target_increment)
        println(Core.stdout, "heap_target_increment=", opts.heap_target_increment)
    end
    @static if hasfield(Base.JLOptions, :hard_heap_limit)
        println(Core.stdout, "hard_heap_limit=", opts.hard_heap_limit)
    end
    return 0
end
