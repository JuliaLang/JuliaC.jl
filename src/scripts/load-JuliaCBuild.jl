# This file is a part of Julia. License is MIT: https://julialang.org/license

# Load the package next to this file, without adding it to the environment of the program
const JuliaCBuild = let env = joinpath(@__DIR__, "JuliaCBuild")
    pushfirst!(LOAD_PATH, env)
    try
        Base.require(Base.PkgId(Base.UUID("8de45fbc-86b1-427e-8609-9e5403b53bf5"), "JuliaCBuild"))
    finally
        popfirst!(LOAD_PATH)
    end
end
