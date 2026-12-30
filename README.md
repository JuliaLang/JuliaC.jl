## JuliaC

JuliaC is a companion to [PackageCompiler](https://github.com/JuliaLang/PackageCompiler.jl) that streamlines turning Julia code into a native executable, shared library, system image, or intermediate object/bitcode. It provides:

- A CLI app `juliac`
- A simple library API with explicit "compile → link → bundle" steps
- Optional bundling of `libjulia`/stdlibs and artifacts for portable distribution
- Optional trimming of IR, metadata, and unreachable code for smaller binaries on Julia 1.12+

Built on top of `PackageCompiler.jl`.

### Requirements

- Julia 1.12+
- A working C compiler (`clang`/`gcc` on macOS/Linux; MSYS2 mingw on Windows)

### Installation
Install JuliaC as a [Julia app](https://pkgdocs.julialang.org/v1/apps/):

```julia
pkg> app add JuliaC
```

Optional: enable `Pkg` app shims on your shell PATH so you can run `juliac` directly:

```bash
echo 'export PATH="$HOME/.julia/bin:$PATH"' >> ~/.bashrc    # adapt for your shell
```

### Quick start (CLI)

Given an app in `test/AppProject` (see the files in this repository),
compile an executable and produce a self-contained bundle in `build/`:

```bash
juliac \
  --output-exe app_test_exe \
  --bundle build \
  --trim=safe \
  --experimental \
  test/AppProject
```

Notes:
- `--trim[=mode]` enables removing unreachable code; on 1.12 prereleases this implies `--experimental`.
- Define `function @main(args::Vector{String})` in your package or source file to build an executable.
- For simple scripts, a source file may be specified instead of a package directory, but this is not recommended.

### Quick start (without app install)

```bash
julia --project -e "using JuliaC; JuliaC.main(ARGS)" -- \
  --output-exe app_test_exe \
  --bundle build \
  --trim=safe \
  --experimental \
  test/AppProject
```

### CLI reference

- `--output-exe <name>`: Output native executable name (no path). Use `--bundle` to choose destination directory.
- `--output-lib|--output-sysimage|--output-o|--output-bc <path>`: Output path for non-executable artifacts.
- `--project <path>`: Project to instantiate/precompile (defaults to active project).
- `--cpu-target <target>`: CPU target, or list of targets, to compile for, in the syntax of Julia's `--cpu-target` (quote a list for the shell: `--cpu-target='generic;haswell,clone_all'`). Defaults to `JULIA_CPU_TARGET` if set; otherwise to the targets of Julia's system image on Julia 1.13 and later, and to the CPU target of the running Julia before that.
- `--bundle <dir>`: Copy required Julia libs/stdlibs and artifacts next to the output; also sets a relative rpath.
- `--bundle-lazy-artifacts`: Also copy lazy artifacts into the bundle (off by default; opt in
  when your dependencies download artifacts on first use).
- `--privatize[=<salt>]`: Prefix bundled `libjulia` filenames and symbol versions with a salt
  (Unix), isolating runtimes loaded into the same process. By default, the salt is derived
  from the product and Julia versions. An explicit salt must match
  `[A-Za-z_][A-Za-z0-9_]*` and contain at most 8 characters.
- `--trim[=mode]`: Enable code trimming (e.g. `--trim=safe`). Use `--trim=no` to disable.
- `--compile-ccallable`: Export `ccallable` entrypoints (see C-callable section).
- `--experimental`: Forwarded to Julia; required for `--trim` on some builds.
- `--verbose`: Print underlying commands and timing.
- `<file>`: The Julia entry file or package to compile (must define `@main` for executables).

### Library API

```julia
using JuliaC

img = ImageRecipe(
    output_type = "--output-exe",
    file        = "test/AppProject",
    trim_mode   = "safe",
    add_ccallables = false,
    verbose     = true,
)

link = LinkRecipe(
    image_recipe = img,
    outname      = "build/app_test_exe",
)

bun = BundleRecipe(
    link_recipe = link,
    output_dir  = "build", # or `nothing` to skip bundling
)

compile_products(img)
link_products(link)
bundle_products(bun)
```

### Bundling and rpath

When `--bundle` (or `BundleRecipe.output_dir`) is set, JuliaC:
- Places the executable in `<output_dir>/bin` and libraries in `<output_dir>/lib` and `<output_dir>/lib/julia` (Windows: everything under `<output_dir>/bin`).
- Copies required artifacts alongside the bundle.
- Links your output with a relative rpath so the executable finds sibling libs (Unix uses `@loader_path/../lib` or `$ORIGIN/../lib`).
- On macOS, creates convenience versioned `.dylib` symlinks if missing.

This produces a relocatable directory you can distribute.

When using the Library API, set `rpath = "@bundle"` in `LinkRecipe` to use relative rpaths
suitable for a relocatable bundle. The default (`"@julia"`) uses absolute paths to the
current Julia installation, which is convenient for development but not for distribution.

### Trimming

On Julia 1.12+, JuliaC can exclude code proven not to be reachable from entry points, reducing
binary size:

```bash
--trim=safe
```

On certain builds, `--trim` requires `--experimental` (JuliaC will pass it through if needed).

### C-callable entrypoints

If you pass `--compile-ccallable` (or set `ImageRecipe.add_ccallables = true`), JuliaC will export `ccallable` entrypoints discovered in your code. This is often used when building libraries intended to be called from C or other languages.

### Build hooks (experimental)

A trimmed program has no compiler, so code that is normally compiled on demand, such as GPU kernels, has to be compiled during the build. With `--trim` on Julia 1.14+, packages and package extensions can take part in that by defining one or both of these functions in their top-level module:

```julia
# whether this is a trimmed program. JuliaC redefines this function to return `true`.
__juliac_trim__() = false

# called once, when the code of the program is final
function __juliac_finalize__(code, ctx)
    for (ci, src) in code
        # look for objects the program uses, and fill them in
    end
end
```

Code that checks `__juliac_trim__()` has no overhead in regular sessions, as Julia evaluates the call at compile time. A package can thus use it to refer to a mutable placeholder instead of compiling code, look for such placeholders in the code passed to `__juliac_finalize__`, and fill them in. While hooks run, the function still returns `false`.

`code` contains the `(Core.CodeInstance, Core.CodeInfo)` pairs that end up in the program, including code that is only reachable after JuliaC's own overrides (e.g., the target of a `Base.invokelatest` call). It is shared by all hooks, so don't modify it. `ctx` is a named tuple; access its fields by name, as others may be added:

- `ctx.mod`: the module of the program, i.e., the package that is compiled, or `Main` for a script.
- `ctx.source`: the absolute path of the package directory or script that was given to JuliaC.
- `ctx.julia`: a `Cmd` that starts Julia with the project, load path, depot path and working directory of the build, no startup file, and a CPU target that regular sessions accept. Use it to run compilers, as packages aren't fully initialized during a build. That process can load the same packages, but it doesn't have the methods a script defines, and it runs the `__init__` functions that the build defers until the program starts.
- `ctx.modified`: whether `atexit` hooks, finalizers or tasks added definitions or entry points after the program was loaded. A process started with `ctx.julia` doesn't have those. `false` doesn't prove that such a process agrees with the program, as explained below.

Hooks have to respect the following:

- They can't add methods or entry points, or load packages. The build fails if a hook, or a task it started, does.
- They run after the `atexit` hooks, when Julia's global state (such as the load path, depot path, active project and `Sys.BINDIR`) has been reset, and with finalizers disabled.
- They shouldn't store `ctx` anywhere the program can reach it, as the command contains the environment variables of the build.

Both `ctx.modified` and the check that hooks don't change the program compare Julia's world counter and the entry points: the former from just before `atexit` hooks run, after JuliaC added its own overrides, until the code of the program is collected, and the latter from before to after the hooks. They don't detect changes to global variables, `ccallable` registrations of existing methods, or definitions that another task adds while JuliaC installs its overrides, including by running a finalizer, as finalizers are only held on the task that builds the program.

The hooks, and the `Core.CodeInstance` and `Core.CodeInfo` objects they get, may change in any release.

### Platform notes

- macOS/Linux: requires `clang` or `gcc` available on PATH
- Windows: looks for a MinGW compiler via `LazyArtifacts` or `JULIA_CC`
- You can override the compiler with `ENV["JULIA_CC"]` (e.g. `clang`/`gcc` path)

### Acknowledgements

JuliaC builds on `PackageCompiler.jl` and Julia's own build machinery. Many thanks to their authors and contributors.

### Contributing

Issues and PRs are welcome. Please provide OS, Julia version, and a minimal reproducer when reporting problems.

### License

MIT. See the LICENSE file for details.
