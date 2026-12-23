module LibTest

Base.@ccallable function jc_add_one(x::Cint)::Cint
    # this convoluted logic is to check that we support reshape with `Colon()`,
    # which tries to `show(::IO, ::Colon)` internally and used to fail
    m = reshape([x,x,x,x], :, 2)
    return m[1,1] + 1
end

Base.@ccallable function jc_regex_check(x::Cint)::Cint
    # Construct at run time, after the host's first call has initialized the runtime.
    return occursin(Regex("^julia[0-9]+\$"), "julia" * string(x)) ? Cint(1) : Cint(0)
end

end # module

