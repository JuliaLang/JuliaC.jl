# what is known of the file of a library without opening it
module LibraryFiles
using Test, LazyJLLWrappers
using Base.Libc.Libdl: LazyLibrary, LazyLibraryPath, BundledLazyLibraryPath
include(joinpath(@__DIR__, "..", "src", "scripts", "juliac-library-files.jl"))

struct DirGetter end

@testset "library_file" begin
    @test library_file(LazyLibrary(BundledLazyLibraryPath("libfoo.so"))) ==
          (; filename = "libfoo.so", path = "libfoo.so", root = :julia)
    @test library_file("libfoo") == (; filename = "libfoo", path = "libfoo", root = nothing)
    @test library_file(:libfoo) == (; filename = "libfoo", path = "libfoo", root = nothing)
    @test library_file(nothing) == (; filename = nothing, path = nothing, root = nothing)
    @test library_file(LazyLibrary("/opt/lib/libfoo.so.2")) ==
          (; filename = "libfoo.so.2", path = "/opt/lib/libfoo.so.2", root = nothing)
    # a computed path piece hides the file (name) until the path is computed
    @test library_file(LazyLibrary(LazyLibraryPath("/opt", DirGetter()))) ==
          (; filename = nothing, path = nothing, root = nothing)
    @test library_file(LazyLibrary(LazyLibraryPath(DirGetter(), "libfoo.so"))) ==
          (; filename = "libfoo.so", path = nothing, root = nothing)
    hash = Base.SHA1("0123456789abcdef0123456789abcdef01234567")
    lib = LazyLibrary(LazyLibraryPath(LazyJLLWrappers.LazyArtifactDir(hash), "lib", "libfoo.so"))
    @test library_file(lib) == (; filename = "libfoo.so", path = joinpath("lib", "libfoo.so"), root = hash)
end
end
