cflags() = JuliaC.JuliaConfig.march_flags()

# CPU target for the builds that do not trim. Those compile all of Base and the stdlibs, and by
# default they do so once per target of Julia's own image. On Julia 1.13 that takes about 20 GB
# of memory on aarch64 (9 GB on x86_64), more than a hosted CI runner has. One target is enough
# for what these tests check; `cpu_target.jl` covers multiple targets with trimmed builds.
const NOTRIM_CPU_TARGET = "generic"
