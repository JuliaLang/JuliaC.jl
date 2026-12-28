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

### Experimental build hooks

A trimmed program has no compiler, so code that is normally compiled on demand, such as GPU
kernels, has to be compiled during the build. With `--trim` on Julia 1.14+, JuliaC calls two
optional functions of every loaded package and package extension, once per build:

```julia
function __juliac_prepare__(usermod)
    # the program has been loaded: add methods or entry points
end

function __juliac_finalize__(code, usermod)
    # the code of the program is final: iterate its `(ci, src)`, and fill in objects it uses
end
```

`usermod` is the module of the program: the package that is compiled, or `Main` for a script.
`code` contains the `(Core.CodeInstance, Core.CodeInfo)` pairs that end up in the program,
including code that is only reachable after JuliaC's own overrides (e.g., the target of a
`Base.invokelatest` call). It is shared by all hooks, so don't modify it.

A package can thus define methods in `__juliac_prepare__` that refer to mutable placeholders,
look for these in the code passed to `__juliac_finalize__`, and fill them in.

- `__juliac_finalize__` can't add methods or entry points. It runs after the `atexit` hooks, when
  Julia's global state (such as the load path, depot path, active project, `Sys.BINDIR` and
  `stderr`) has been reset, and with finalizers disabled. Read that state and load packages in
  `__juliac_prepare__`. Packages with an `__init__` become part of the program.
- Run compilers in another process. It can load the same packages, but doesn't know about methods
  that were added during the build, or that are defined by a script.
- For that reason, the build fails if more than one `__juliac_prepare__` hook changes the program,
  or if `atexit` hooks or finalizers do after a hook did. Any definition counts, as does loading a
  package, so a hook that always adds methods can't be combined with another one that does. This
  restriction is provisional. Changes to global variables aren't detected, and finalizer
  inhibition is task-local (so hooks shouldn't run finalizers in other tasks).
- The hooks, and the `Core.CodeInstance` and `Core.CodeInfo` objects they get, may change in any
  release.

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
