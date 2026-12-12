using Test
using JuliaC
using Libdl
using LIEF_Patchelf_jll

const ROOT = abspath(joinpath(@__DIR__, ".."))
# The project for `juliac` subprocesses. The active project of the tests has a manifest
# that locates JuliaC's dependencies; an installed JuliaC may have none in its own directory.
const JULIAC_PROJECT = something(Base.active_project(), ROOT)
const TEST_PROJ = abspath(joinpath(@__DIR__, "AppProject"))
const TEST_SRC = joinpath(TEST_PROJ, "src", "test.jl")
const TEST_LIB_PROJ = abspath(joinpath(@__DIR__, "lib_project"))
const TEST_LIB_SRC = joinpath(TEST_LIB_PROJ, "src", "libtest.jl")

include("utils.jl")

include("cpu_target.jl")
include("programatic.jl")
include("cli.jl")
include("spaces.jl")
include("trimming.jl")
include("quiet.jl")
