# This file is a part of Julia. License is MIT: https://julialang.org/license

# Patches to methods of Base that the runtime calls, needed for trimming. These cannot be
# overlays, since the runtime does not know about those.

@patch Base wait_forever() = while true; wait(); end

@patch Base.GMP begin
    # GMP's setup, without its version check
    function _setup_gmp()
        try
            ccall((:__gmp_set_memory_functions, libgmp), Cvoid,
                (Ptr{Cvoid},Ptr{Cvoid},Ptr{Cvoid}),
                cglobal(:jl_gc_counted_malloc),
                cglobal(:jl_gc_counted_realloc_with_old_size),
                cglobal(:jl_gc_counted_free_with_size))
        catch ex
            Base.showerror_nostdio(ex, "WARNING: Error during initialization of module GMP")
        end
        # This only works with a patched version of GMP, ignore otherwise
        try
            ccall((:__gmp_set_alloc_overflow_function, libgmp), Cvoid,
                (Ptr{Cvoid},),
                cglobal(:jl_throw_out_of_memory_error))
            ALLOC_OVERFLOW_FUNCTION[] = true
        catch ex
            # ErrorException("ccall: could not find function...")
            if !(ex isa ErrorException)
                rethrow()
            end
        end
        return nothing
    end

    if isdefined(@__MODULE__, :GMPOnLoad)
        # GMP is set up when `libgmp` is first loaded
        (::GMPOnLoad)() = _setup_gmp()
    else
        function __init__()
            _setup_gmp()
            ZERO.alloc, ZERO.size, ZERO.d = 0, 0, C_NULL
            ONE.alloc, ONE.size, ONE.d = 1, 1, pointer(_ONE)
        end
    end
end
