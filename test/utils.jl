cflags() = JuliaC.JuliaConfig.march_flags()

# notrim takes a while so only build one target
const NOTRIM_CPU_TARGET = "generic"
