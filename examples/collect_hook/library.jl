using PrebuiltDemo

# Separate C entry points make both marker specializations reachable without a Julia main.
Base.@ccallable square_code()::Cstring = pointer(PrebuiltDemo.prebuilt(PrebuiltDemo.square, Tuple{Int}))
Base.@ccallable cube_code()::Cstring = pointer(PrebuiltDemo.prebuilt(PrebuiltDemo.cube, Tuple{Int}))
