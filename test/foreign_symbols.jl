# link modes of the libraries of foreign symbol references, from `--link` specs
module ForeignSymbols
using Test, JSON
using Base.Libc.Libdl: LazyLibrary, LazyLibraryPath
include(joinpath(@__DIR__, "..", "src", "scripts", "juliac-foreign-symbols.jl"))

struct DirGetter end
const libbar = LazyLibrary("/opt/lib/libbar.so.1")
const libcomputed = LazyLibrary(LazyLibraryPath(DirGetter(), "libcomputed.so"))
const libhidden = LazyLibrary(LazyLibraryPath("/opt", DirGetter()))
# stand-ins for `Compiler.ForeignSymbolReference`s
ref(kind, symbol, library) = (; ci = nothing, stmt = 1, kind, symbol, library)
const refs = [ref(:ccall, :f, "libfoo"), ref(:ccall, :f, "libfoo"), ref(:cglobal, :v, "libfoo"),
              ref(:ccall, :g, libbar), ref(:ccall, :abs, nothing),
              ref(:ccall, :c, libcomputed), ref(:ccall, :h, libhidden)]
modes(policy) = Dict(link.library => link.mode for link in policy)

@testset "foreign link policy" begin
    # by short name; everything else is lazy
    policy = foreign_link_policy(refs, ["dynamic" => "foo", "static" => "bar"]; trim = false)
    @test modes(policy) == Dict("libfoo" => "dynamic", libbar => "static", nothing => "lazy",
                                libcomputed => "lazy", libhidden => "lazy")
    @test [r.symbol => mode for (r, mode) in native_links(refs, policy)] ==
          [:f => :dynamic, :f => :dynamic, :v => :dynamic, :g => :static]
    # a library is matched by the short name of its file, even with a computed directory
    policy = foreign_link_policy(refs, ["dynamic" => "computed"]; trim = false)
    @test modes(policy)[libcomputed] == "dynamic"
    # `all`, except a library whose file is not known and one given otherwise
    policy = foreign_link_policy(refs, ["dynamic" => "all", "lazy" => "bar"]; trim = false)
    @test modes(policy) == Dict("libfoo" => "dynamic", libbar => "lazy", nothing => "dynamic",
                                libcomputed => "dynamic", libhidden => "lazy")
    @test (refs[5] => :dynamic) in native_links(refs, policy)
end

@testset "foreign symbol report and link inputs" begin
    policy = foreign_link_policy(refs, ["dynamic" => "foo", "dynamic" => "bar"]; trim = false)
    syms = JSON.parse(sprint(write_foreign_symbols, refs, policy))
    # each kind, symbol and library once
    @test length(syms) == 6
    f = only(filter(s -> s["symbol"] == "f", syms))
    @test f == Dict("kind" => "ccall", "symbol" => "f", "library" => "libfoo", "filename" => "libfoo",
                    "location" => Dict("root" => "path", "path" => "libfoo"), "link" => "dynamic")
    g = only(filter(s -> s["symbol"] == "g", syms))
    @test g["library"] === nothing && g["filename"] == "libbar.so.1" && g["link"] == "dynamic"
    @test only(filter(s -> s["symbol"] == "h", syms))["location"] === nothing
    inputs = sprint(write_link_inputs, policy)
    @test occursin("name = \"foo\"", inputs) && occursin("path = \"/opt/lib/libbar.so.1\"", inputs)
    @test count("[[library]]", inputs) == 2
end
end
