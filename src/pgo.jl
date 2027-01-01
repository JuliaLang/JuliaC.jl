# Profile-guided optimization: link an instrumented copy of the program, run the training
# workload with it, and optimize the functions that ran again, with the counts.

# Installs the LLVM tools for the LLVM version of this Julia, and returns a function that
# makes the `Cmd` for a tool. They are large, so JuliaC doesn't depend on them.
function llvm_tools(recipe::ImageRecipe)
    version = string(Base.libllvm_version)
    script = """
        using Pkg
        Pkg.activate(; temp=true)
        Pkg.add(name="LLVM_jll", version=$(repr(version)))
        using LLVM_jll
        write(ARGS[1], LLVM_jll.artifact_dir, '\\n', LLVM_jll.LIBPATH[])
        """
    out = tempname()
    cmd = addenv(`$(build_julia_cmd()) --startup-file=no -e $script $out`,
                 "JULIA_LOAD_PATH" => nothing, "JULIA_PROJECT" => nothing)
    recipe.quiet || println("Installing LLVM_jll v$version for PGO")
    run_with_suppressed_output(cmd; quiet=!recipe.verbose) ||
        error("Could not install LLVM_jll v$version, which PGO needs.")
    artifact_dir, libpath = readlines(out)
    libpath_var = Sys.iswindows() ? "PATH" : Sys.isapple() ? "DYLD_FALLBACK_LIBRARY_PATH" : "LD_LIBRARY_PATH"
    return tool -> addenv(`$(joinpath(artifact_dir, "tools", tool))`, libpath_var => libpath)
end

# Rewrites the textual IR of one module of the image so that its functions can be moved to
# another module. Returns the names of the functions that can be moved.
function prepare_module(file::AbstractString)
    ir = read(file, String)
    # Every module has its own value for this flag, which only Julia's own passes use
    flag = match(r"^(!\d+) = !\{i32 \d+, !\"julia\.mv\.suffix\""m, ir)
    names, alias_targets = Set{String}(), Set{String}()
    open(file, "w") do io
        for line in eachline(IOBuffer(ir); keep=true)
            if startswith(line, "define ")
                # Every module has a copy of the Float16 conversions
                line = replace(line, r"^define internal " => "define linkonce_odr hidden ")
                name = match(r"@(?:\"([^\"\\]+)\"|([\w.$-]+))\(", line)
                name === nothing || push!(names, something(name[1], name[2]))
            elseif (alias = match(r"^@.* alias .*@\"?([^\"\s,]+)", line)) !== nothing
                # An alias has to be in the same module as its target
                push!(alias_targets, alias[1])
            elseif flag !== nothing && startswith(line, "!llvm.module.flags = ")
                line = replace(line, Regex("$(flag[1])\\b(, )?") => "")
                line = replace(line, ", }" => "}")
            end
            write(io, line)
        end
    end
    return setdiff!(names, alias_targets)
end

# What Julia tells LLVM about memory is only valid within one Julia function, and until GC
# frames are added. Once LLVM has inlined one into another, it would reorder or drop memory
# accesses that do alias. It would also drop references from GC frames, since the functions that
# allocate are declared not to read them.
function strip_memory_info(file::AbstractString)
    metadata = r", !(?:tbaa|tbaa\.struct|alias\.scope|noalias|invariant\.load) !\d+"
    ir = read(file, String)
    open(file, "w") do io
        for line in eachline(IOBuffer(ir); keep=true)
            if startswith(line, "attributes #")
                # A group may not be empty, so this keeps the default
                line = replace(line, r"\bmemory\([^()]*\)" => "memory(readwrite)",
                                     r" allockind\(\"[^\"]*\"\)" => "")
            elseif !startswith(line, '@')
                line = replace(line, metadata => "", r"(?<=[ (])noalias (?!!)" => "")
            end
            write(io, line)
        end
    end
end

# The names of the functions that ran, from a profile in LLVM's text format
function executed_functions(profile::AbstractString)
    executed = Set{String}()
    # LLVM's tools write Windows line endings there
    text = replace(read(profile, String), "\r\n" => "\n")
    for record in eachsplit(text, "\n\n"; keepempty=false)
        # name, hash, number of counters, counters
        fields = filter(!startswith(r"[#:]"), split(record, '\n'; keepempty=false))
        any(!=("0"), @view fields[4:end]) && push!(executed, fields[1])
    end
    return executed
end

function check_pgo_supported(recipe::ImageRecipe)
    (Sys.islinux() || Sys.isapple() || Sys.iswindows()) && Sys.WORD_SIZE == 64 ||
        error("PGO is only supported on 64-bit Linux, macOS and Windows.")
    recipe.output_type in ("--output-o", "--output-bc") &&
        error("PGO has to run a linked product, so it can't be used with $(recipe.output_type).")
    return nothing
end

# Writes the object archive `recipe.img_path` from the bitcode archive `bitcode`, optimized
# with the counts from calling `recipe.pgo_train` on an instrumented product. `tools` is from
# `llvm_tools`, and `dir` is for temporary files.
function pgo_optimize(recipe::ImageRecipe, tools, bitcode::AbstractString, dir::AbstractString)
    function run_tool(tool, args)
        cmd = `$(tools(tool)) $args`
        recipe.verbose && println("Running: $(Cmd(cmd.exec))")
        run_with_suppressed_output(cmd; quiet=recipe.quiet) || error("$tool failed")
    end
    # On Windows, Julia 1.14 and later write bitcode that is marked as ELF
    target = Sys.iswindows() ? `-mtriple=x86_64-w64-windows-gnu` : ``
    function emit_object(file)
        run_tool("llc", `$target -O2 -filetype=obj -relocation-model=pic -pgso=false $file -o $file.o`)
        return file * ".o"
    end
    parallel_map(f, xs) = asyncmap(f, xs; ntasks=Sys.CPU_THREADS)

    modules = mkdir(joinpath(dir, "modules"))
    run_tool("llvm-ar", `x --output=$modules $bitcode`)
    # The other modules have the data of the image
    is_text = startswith("text") ∘ basename
    text = filter(is_text, readdir(modules; join=true))
    isempty(text) && error("Found no code in the bitcode of $(recipe.file)")
    data = parallel_map(emit_object, filter(!is_text, readdir(modules; join=true)))

    instrumented = parallel_map(text) do file
        # Value profiling needs compiler-rt's profile runtime
        run_tool("opt", `$target -passes=pgo-instr-gen,instrprof -disable-vp $file -o $file.instrumented`)
        emit_object(file * ".instrumented")
    end
    profiles = mkdir(joinpath(dir, "profiles"))
    runtime = joinpath(dir, "runtime.o")
    run(`$(get_compiler_cmd()) -O2 -fPIC -DJULIAC_PGO_DIR=$(repr(profiles)) -c $(joinpath(SCRIPTS_DIR, "juliac-pgo-runtime.c")) -o $runtime`)
    training_recipe = ImageRecipe(; recipe.output_type, recipe.quiet, recipe.verbose,
                                  img_path=joinpath(dir, "instrumented.a"),
                                  extra_objects=[recipe.extra_objects; runtime])
    run_tool("llvm-ar", `rcs $(training_recipe.img_path) $instrumented $data`)
    link = LinkRecipe(image_recipe=training_recipe, outname=joinpath(dir, "instrumented"),
                      ld_flags=recipe.pgo_ld_flags)
    link_products(link)

    recipe.quiet || println("Running the PGO training workload")
    # Windows has no rpath to find Julia's libraries with
    env = Sys.iswindows() ? ("PATH" => string(Sys.BINDIR, ";", ENV["PATH"]),) : ()
    withenv(() -> recipe.pgo_train(link.outname), env...)
    raw = readdir(profiles; join=true)
    isempty(raw) &&
        error("The PGO training workload wrote no profile. It has to run the program, which has to exit normally.")
    profile = joinpath(dir, "profile")
    run_tool("llvm-profdata", `merge $raw -o $profile`)
    run_tool("llvm-profdata", `merge -text $profile -o $profile.txt`)
    executed = executed_functions(profile * ".txt")

    # Move the functions that ran to one module, so that LLVM can inline them into each other.
    # The others are not optimized again, since the profile says nothing about them.
    split_modules = parallel_map(text) do file
        ir = file * ".ll"
        run_tool("llvm-dis", `$file -o $ir`)
        names = intersect!(prepare_module(ir), executed)
        isempty(names) && return (nothing, emit_object(ir))
        # There can be too many for the command line
        args = file * ".args"
        write(args, join(("\"-func=$name\"" for name in names), '\n'))
        run_tool("llvm-extract", `@$args $ir -o $file.hot`)
        run_tool("llvm-extract", `-delete @$args $ir -o $file.cold`)
        return (file * ".hot", emit_object(file * ".cold"))
    end
    hot = filter(!isnothing, first.(split_modules))
    isempty(hot) && error("The PGO training workload ran none of the compiled code.")
    linked = joinpath(dir, "hot.ll")
    run_tool("llvm-link", `-S $hot -o $linked`)
    strip_memory_info(linked)
    optimized = joinpath(dir, "hot.bc")
    # Training doesn't take every branch, so don't optimize the others for size. Inlining must not
    # add alias information again.
    run_tool("opt", `$target -passes=pgo-instr-use,default\<O2\> -pgo-test-profile-file=$profile -disable-vp -pgso=false -enable-noalias-to-md-conversion=false $linked -o $optimized`)
    rm(recipe.img_path; force=true)
    run_tool("llvm-ar", `rcs $(recipe.img_path) $(emit_object(optimized)) $(last.(split_modules)) $data`)
    return nothing
end

# The training workload for a command line, in which `{}` stands for the instrumented product
function pgo_train_command(command::AbstractString)
    args = Base.shell_split(command)
    any(contains("{}"), args) ||
        error("--pgo expects a command that runs the program as `{}`, got: $command")
    return function (product)
        cmd = Cmd(replace.(args, "{}" => product))
        success(pipeline(cmd; stdin=devnull, stdout=devnull, stderr)) ||
            error("The PGO training command failed: $cmd")
    end
end
