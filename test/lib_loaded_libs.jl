module LibLoadedLibs
# Built with `use_loaded_libs = true` (see libdl_overrides.jl): opens a library by its absolute
# path, as JLL packages do, and stores the handles in `Ptr{Cvoid}` fields, as LLVM.jl does.
const Libdl = Base.Libc.Libdl

# like LLVM.jl's `Library`, with fields of several types
mutable struct Library
    const name::Symbol
    path::String
    extra_path::String
    handle::Ptr{Cvoid}
    extra_handle::Ptr{Cvoid}
    const table::Vector{Ptr{Cvoid}}
end

@noinline function load!(lib::Library)
    lib.handle = Libdl.dlopen(lib.path)
    lib.extra_handle = lib.extra_path == lib.path ? lib.handle : Libdl.dlopen(lib.extra_path)
    return lib
end

Base.@ccallable function jc_reopen_libz()::Cint
    # nothing has used PCRE yet in this process
    path = Libdl.dlpath(Libdl.dlopen("libz"))
    lib = load!(Library(:libz, path, path, C_NULL, C_NULL, Ptr{Cvoid}[]))
    # opening it again by its absolute path finds the loaded library
    return Cint(lib.handle != C_NULL && lib.extra_handle == lib.handle &&
                Libdl.dlopen(lib.path) == lib.handle)
end

end
