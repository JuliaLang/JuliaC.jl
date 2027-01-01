# Run by libdl_overrides.jl in a separate process, since the script replaces `Libdl.dlopen`:
#     julia libdl_overrides_session.jl <juliac-libdl-overrides.jl>
using Libdl, Test

include(ARGS[1])

keys = if Sys.iswindows()
    ("LibZ-1.DLL" => "libz-1.dll", "libz.dll" => "libz.dll")
elseif Sys.isapple()
    ("libz.dylib" => "libz.dylib", "libz.1.3.1.dylib" => "libz.1.dylib",
     "libz.a.1.dylib" => "libz.a.1.dylib", "libz.1..2.dylib" => "libz.1..2.dylib", "libz" => "libz")
else
    ("libz.so" => "libz.so", "libz.so.1.3.1" => "libz.so.1", "libLLVM.so.18.1jl" => "libLLVM.so.18.1jl",
     "lib.sole.so.3" => "lib.sole.so.3", "libz.so.1a" => "libz.so.1a", "libz" => "libz")
end
for (name, key) in keys
    @test Libdl._soname_key(joinpath("/some/dir", name)) == key
end

# an absolute path finds a loaded library with the same key
h = Libdl.dlopen("libjulia")
@test Libdl.dlopen(Libdl.dlpath(h)) == h
