module JuliaC

using Pkg
using TOML
using PackageCompiler
using LazyArtifacts
using RelocatableFolders
using Preferences

@static if VERSION >= v"1.12.0-rc1"

include("JuliaConfig.jl")
const SCRIPTS_DIR = @path joinpath(@__DIR__, "scripts")

Base.@kwdef mutable struct ImageRecipe
    # codegen options
    cpu_target::Union{String, Nothing} = nothing
    output_type::String = ""
    trim_mode::Union{String, Nothing} = nothing
    add_ccallables::Bool = false
    # build options
    file::String = ""
    julia_args::Vector{String} = String[]
    project::String = ""
    instantiated_project::String = ""
    img_path::String = ""
    # compile-time configuration
    verbose::Bool = false
    quiet::Bool = false
    use_loaded_libs::Bool = false
    # C shim sources to compile and link into the final artifact
    c_sources::Vector{String} = String[]
    cflags::Vector{String} = String[]
    extra_objects::Vector{String} = String[]
    export_abi::Union{String, Nothing} = nothing
    # How the libraries of foreign symbols are linked: pairs of a mode (`static`, `dynamic` or
    # `lazy`) and a library spec, or `all` for all other libraries (see `--link`)
    links::Vector{Pair{String,String}} = Pair{String,String}[]
    export_foreign_symbols::Union{String, Nothing} = nothing
    # The files of the libraries linked natively, written by the compile step
    link_inputs_path::Union{String, Nothing} = nothing
    # Julia CLI option overrides applied via jl_parse_opts in a constructor before jl_init.
    # Keys and values use Julia CLI syntax (e.g. "handle-signals" => "no", "threads" => "1").
    # Auto-populated with safe defaults for --output-lib.
    jl_options::Dict{String,String} = Dict{String,String}()
end

"""
Recipe for linking the compiled products into a single executable or library.

The `rpath` field controls how the linker sets the runtime library search path.
It accepts magic strings or custom paths:
- `"@julia"` (default): Use absolute paths to the Julia installation's libraries.
  This makes it easy to run demos without bundling.
- `"@bundle"`: Use relative rpaths for the standard bundle layout (`../lib` on Unix, `bin` on Windows).
  This is automatically set when using `--bundle` via the CLI.
- Custom path (e.g., `"../lib"`): Use a custom relative rpath.
"""
Base.@kwdef mutable struct LinkRecipe
    image_recipe::ImageRecipe = ImageRecipe()
    outname::String = ""
    rpath::String = RPATH_JULIA
    ld_flags::Vector{String} = String[]
    # Directories to search for the libraries linked natively (as for `-L<dir>`)
    library_dirs::Vector{String} = String[]
    # Library files linked natively that the bundle copies into its library directory
    bundled_libraries::Vector{String} = String[]
end

Base.@kwdef mutable struct BundleRecipe
    link_recipe::LinkRecipe = LinkRecipe()
    output_dir::Union{String, Nothing} = nothing # if nothing, don't bundle
    libdir::String = Sys.iswindows() ? "bin" : "lib"
    # `true` derives a salt; a `String` supplies one explicitly.
    privatize::Union{Bool,String} = false
    bundle_lazy_artifacts::Bool = false
end

include("compiling.jl")
include("linking.jl")
include("runtime_libraries.jl")
include("bundling.jl")
include("patchversion.jl")
include("privatize_common.jl")
include("privatize_linux.jl")
include("privatize_macos.jl")

export ImageRecipe, LinkRecipe, BundleRecipe
export compile_products, link_products, bundle_products


# Helper: validate executable name is a bare name (no directories)
_is_name_only(s::AbstractString) = (basename(s) == s) && !isabspath(s) && !occursin('\\', s)

is_trim_enabled(recipe::ImageRecipe) = recipe.trim_mode !== nothing && recipe.trim_mode != "no"
is_privatize_enabled(recipe::BundleRecipe) = recipe.privatize !== false
# Print CLI usage/help
function _print_usage(io::IO=stdout)
    println(io, "juliac - compile Julia code into an executable, library, sysimage, object or bitcode")
    println(io)
    println(io, "Usage:")
    println(io, "  juliac [options] <file>|<package directory>")
    println(io)
    println(io, "Options:")
    println(io, "  --output-exe <name>         Output native executable (name only)")
    println(io, "  --output-lib <path>         Output shared library (lib)")
    println(io, "  --output-sysimage <path>    Output shared library (sysimage)")
    println(io, "  --output-o <path>           Output object archive (default for linking)")
    println(io, "  --output-bc <path>          Output LLVM bitcode archive")
    println(io, "  --project <path>            Project to instantiate/precompile")
    println(io, "  --bundle <dir>              Bundle libjulia, stdlibs, and artifacts")
    println(io, "  --bundle-lazy-artifacts     Also bundle lazy artifacts (off by default)")
    println(io, "  --privatize[=<salt>]        Privatize bundled libjulia (Unix), optionally with an explicit salt")
    println(io, "  --trim={no*|safe|unsafe|unsafe-warn}")
    println(io, "                              Build a sysimage including only code provably")
    println(io, "                              reachable from methods marked by calling")
    println(io, "                              `entrypoint`. In unsafe mode, the resulting binary")
    println(io, "                              might be missing needed code and can throw errors.")
    println(io, "                              With unsafe-warn warnings will be printed for")
    println(io, "                              dynamic call sites that might lead to such errors.")
    println(io, "                              In safe mode compile-time errors are given instead.")
    println(io, "  --compile-ccallable         Export ccallable entrypoints")
    println(io, "  --jl-option <key=value>     Set a Julia option using CLI syntax (supported: handle-signals=[yes/no], threads=[N])")
    println(io, "  --export-abi <file>         Emit type / function information for the ABI (in JSON format)")
    println(io, "  -l<spec>                    Link a library dynamically (as `--link dynamic:<spec>`). <spec>")
    println(io, "                              is a name as for the C linker (`-lfoo` is libfoo.so, libfoo.dylib")
    println(io, "                              or foo.dll), or `Pkg.lib` for the library bound to `lib` in `Pkg`")
    println(io, "  --link <mode>:<spec>,...    Link libraries `static` (from their archive), `dynamic`, or")
    println(io, "                              `lazy` (loaded when first called, the default). The spec `all`")
    println(io, "                              gives all other libraries")
    println(io, "  -L<dir>                     Search <dir> for the libraries linked static or dynamic")
    println(io, "  --export-foreign-symbols <file> Emit the foreign symbols of the image (in JSON format)")
    println(io, "  --experimental              Forwarded to Julia (needed for --trim)")
    println(io, "  --verbose                   Print commands and timings")
    println(io, "  --quiet                     Suppress build output unless a step fails")
    println(io, "  --version                   Print juliac and julia version")
    println(io, "  -h, --help                  Show this help")
    println(io)
    println(io, "Examples:")
    println(io, "  juliac --output-exe app ./MyApp.jl --bundle build --trim=safe")
    println(io, "  juliac --output-lib build/libmylib --project ./MyLib.jl src/libentry.jl")
end

function _print_version(io::IO=stdout)
    println(io, "juliac version $(pkgversion(JuliaC)), julia version $(VERSION)")
end

# CLI app entrypoint for Pkg apps
function _parse_cli_args(args::Vector{String})
    image_recipe = ImageRecipe()
    link_recipe = LinkRecipe(image_recipe=image_recipe)
    bundle_recipe = BundleRecipe(link_recipe=link_recipe)
    bundle_specified = false

    i = 1
    while i <= length(args)
        arg = args[i]
        if arg == "--output-exe" || arg == "--output-lib" || arg == "--output-sysimage" || arg == "--output-o" || arg == "--output-bc"
            image_recipe.output_type == "" || error("Multiple output types specified")
            image_recipe.output_type = arg
            i == length(args) && error("Output specifier requires an argument")
            name_or_path = args[i+1]
            if arg == "--output-exe" && !_is_name_only(name_or_path)
                error("--output-exe expects a name (no path). Got: " * name_or_path)
            end
            link_recipe.outname = name_or_path
            i += 1
        elseif startswith(arg, "--trim=")
            # Enable trim and parse mode for compile-time handling
            mode = split(arg, '='; limit=2)[2]
            image_recipe.trim_mode = mode
        elseif arg == "--trim"
            image_recipe.trim_mode = "safe"
        elseif arg == "--experimental"
            push!(image_recipe.julia_args, arg)
        elseif arg == "--compile-ccallable"
            image_recipe.add_ccallables = true
        elseif startswith(arg, "--jl-option")
            if startswith(arg, "--jl-option=")
                kv = split(arg, '='; limit=2)[2]
            else
                i == length(args) && error("--jl-option requires a key=value argument")
                kv = args[i+1]
                i += 1
            end
            occursin('=', kv) || error("--jl-option expects key=value, got: $kv")
            k, v = split(kv, '='; limit=2)
            image_recipe.jl_options[String(k)] = String(v)
        elseif arg == "--export-abi"
            i == length(args) && error("--export-abi requires an argument")
            image_recipe.export_abi = args[i+1]
            i += 1
        elseif startswith(arg, "-l") || startswith(arg, "-L")
            if length(arg) > 2
                value = arg[3:end]
            else
                i == length(args) && error("$arg requires an argument")
                value = args[i+1]
                i += 1
            end
            if startswith(arg, "-l")
                push!(image_recipe.links, "dynamic" => value)
            else
                push!(link_recipe.library_dirs, value)
            end
        elseif arg == "--link" || startswith(arg, "--link=")
            if occursin('=', arg)
                value = split(arg, '='; limit=2)[2]
            else
                i == length(args) && error("--link requires an argument")
                value = args[i+1]
                i += 1
            end
            for link in split(value, ','; keepempty=false)
                mode, spec = occursin(':', link) ? split(link, ':'; limit=2) : ("", link)
                mode in ("static", "dynamic", "lazy") && !isempty(spec) ||
                    error("--link expects `static:<spec>`, `dynamic:<spec>` or `lazy:<spec>`, got: $link")
                push!(image_recipe.links, String(mode) => String(spec))
            end
        elseif arg == "--export-foreign-symbols"
            i == length(args) && error("--export-foreign-symbols requires an argument")
            image_recipe.export_foreign_symbols = args[i+1]
            i += 1
        elseif startswith(arg, "--project")
            if occursin('=', arg)
                proj = split(arg, '='; limit=2)[2]
            else
                i == length(args) && error("--project requires an argument")
                proj = args[i+1]
                i += 1
            end
            image_recipe.project = proj
        elseif arg == "--bundle"
            bundle_specified = true
            if i < length(args) && (length(args[i+1]) == 0 || args[i+1][1] != '-')
                bundle_recipe.output_dir = args[i+1]
                i += 1
            end
        elseif arg == "--bundle-lazy-artifacts"
            bundle_recipe.bundle_lazy_artifacts = true
        elseif arg == "--privatize" || startswith(arg, "--privatize=")
            bundle_recipe.privatize = occursin('=', arg) ? validate_salt(split(arg, '='; limit=2)[2]) : true
        elseif arg == "--verbose"
            image_recipe.verbose = true
        elseif arg == "--quiet"
            image_recipe.quiet = true
        else
            if arg[1] == '-' || image_recipe.file != ""
                error("Unexpected argument `$arg`")
            end
            image_recipe.file = arg
        end
        i += 1
    end

    if image_recipe.quiet && image_recipe.verbose
        error("--quiet and --verbose are mutually-exclusive")
    end

    link_recipe.outname == "" && error("No output file specified")
    image_recipe.file == "" && error("No input file specified")
    bundle_recipe.bundle_lazy_artifacts && !bundle_specified &&
            error("--bundle-lazy-artifacts requires --bundle")

    if bundle_specified
        if bundle_recipe.output_dir === nothing
            bundle_recipe.output_dir = abspath(dirname(link_recipe.outname))
        end
        # Use @bundle magic string for standard bundle layout
        link_recipe.rpath = RPATH_BUNDLE
    end
    return image_recipe, link_recipe, bundle_recipe
end

function _main_cli(args::Vector{String}; io::IO=stdout)
    if isempty(args) || any(a -> a == "-h" || a == "--help", args)
        _print_usage(io)
        return
    elseif "--version" in args
        _print_version(io)
        return
    end
    img, link, bun = _parse_cli_args(args)
    compile_products(img)
    link_products(link)
    bundle_products(bun)
end

function (@main)(ARGS)
    _main_cli(ARGS)
end

precompile(main, (Vector{String},))
end

end # module JuliaC
