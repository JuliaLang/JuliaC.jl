# This file is a part of Julia. License is MIT: https://julialang.org/license

# Patches to stdlib needed for trimming

let
    find_loaded_root_module(key::Base.PkgId) = Base.maybe_root_module(key)

    SparseArrays = find_loaded_root_module(Base.PkgId(
        Base.UUID("2f01184e-e22b-5df5-ae63-d93ebab69eaf"), "SparseArrays"))
    # From Julia 1.15, SparseArrays' solvers move to SuiteSparse.jl, and `SparseArrays.CHOLMOD`
    # is not bound while juliac builds. CHOLMOD has had no `__init__` since Julia 1.12:
    # SparseArrays registers the allocator on first use.
    if SparseArrays !== nothing && Base.USE_GPL_LIBS && VERSION < v"1.15.0-"
        @eval SparseArrays.CHOLMOD begin
            function __init__()
                ccall((:SuiteSparse_config_malloc_func_set, :libsuitesparseconfig),
                    Cvoid, (Ptr{Cvoid},), cglobal(:jl_malloc, Ptr{Cvoid}))
                ccall((:SuiteSparse_config_calloc_func_set, :libsuitesparseconfig),
                    Cvoid, (Ptr{Cvoid},), cglobal(:jl_calloc, Ptr{Cvoid}))
                ccall((:SuiteSparse_config_realloc_func_set, :libsuitesparseconfig),
                    Cvoid, (Ptr{Cvoid},), cglobal(:jl_realloc, Ptr{Cvoid}))
                ccall((:SuiteSparse_config_free_func_set, :libsuitesparseconfig),
                Cvoid, (Ptr{Cvoid},), cglobal(:jl_free, Ptr{Cvoid}))
            end
        end
    end

    Artifacts = find_loaded_root_module(Base.PkgId(
        Base.UUID("56f22d72-fd6d-98f1-02f0-08ddc0907c33"), "Artifacts"))
    if Artifacts !== nothing
        @eval Artifacts begin
            function _artifact_str(
                __module__,
                artifacts_toml,
                name,
                path_tail,
                artifact_dict,
                hash,
                platform,
                _::Val{LazyArtifacts}
            ) where LazyArtifacts
                # If the artifact exists, we're in the happy path and we can immediately
                # return the path to the artifact:
                dirs = artifacts_dirs(bytes2hex(hash.bytes))
                for dir in dirs
                    if isdir(dir)
                        return jointail(dir, path_tail)
                    end
                end
                error("Artifact not found")
            end
        end
    end

    Pkg = find_loaded_root_module(Base.PkgId(
        Base.UUID("44cfe95a-1eb2-52ea-b672-e2afdf69b78f"), "Pkg"))
    if Pkg !== nothing
        @eval Pkg begin
            __init__() = rand() #TODO, methods that do nothing don't get codegened
        end
    end

    StyledStrings = find_loaded_root_module(Base.PkgId(
        Base.UUID("f489334b-da3d-4c2e-b8f0-e476e12c162b"), "StyledStrings"))
    if StyledStrings !== nothing
        @eval StyledStrings begin
            __init__() = rand()
        end
    end

    Markdown = find_loaded_root_module(Base.PkgId(
        Base.UUID("d6f4376e-aef5-505a-96c1-9c027394607a"), "Markdown"))
    if Markdown !== nothing
        @eval Markdown begin
            __init__() = rand()
        end
    end

    JuliaSyntaxHighlighting = find_loaded_root_module(Base.PkgId(
        Base.UUID("ac6e5ff7-fb65-4e79-a425-ec3bc9c03011"), "JuliaSyntaxHighlighting"))
    if JuliaSyntaxHighlighting !== nothing
        @eval JuliaSyntaxHighlighting begin
            __init__() = rand()
        end
    end

    # `TOML.print` reaches the types that the parser does not return through one dynamic
    # call. List the ones that are supported instead: other concrete types can be added.
    if isdefined(Base.TOML, :Printer) && isdefined(Base.TOML.Printer, :lower_dynamic)
        Dates = find_loaded_root_module(Base.PkgId(
            Base.UUID("ade2ca70-3891-5945-98fb-dc099432e06a"), "Dates"))
        types = Dates === nothing ? () : (Dates.DateTime, Dates.Date, Dates.Time)
        @eval Base.TOML.Printer begin
            @noinline function lower_dynamic(l::Lowering, @nospecialize(value), @nospecialize(from))
                $((:(value isa $T && return lower_value(l, value, from)) for T in types)...)
                error("TOML.print: values of this type are not supported in a trimmed program")
            end
        end
    end

    REPL = find_loaded_root_module(Base.PkgId(
        Base.UUID("3fa0cd96-eef1-5676-8a61-b3b8758bbffb"), "REPL"))
    # registers faces with StyledStrings, on Julia 1.13 and later
    if REPL !== nothing && isdefined(REPL, :History) && isdefined(REPL.History, :__init__)
        @eval REPL.History begin
            __init__() = rand()
        end
    end
end
