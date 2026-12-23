@testset "macOS tool resolution" begin
    mktempdir() do tmp
        sysdir = joinpath(tmp, "sys")
        emptydir = joinpath(tmp, "empty")
        bindir = joinpath(tmp, "pathbin")
        mkpath(sysdir)
        mkpath(emptydir)
        mkpath(bindir)

        for tool in ("codesign", "xattr")
            systool = joinpath(sysdir, tool)
            pathtool = joinpath(bindir, tool)
            write(systool, "")
            write(pathtool, "")
            if Sys.isunix()
                # Non exec fallback
                chmod(systool, 0o644)
                @test JuliaC._macos_tool(tool; sysdir=sysdir, which=_ -> pathtool) == pathtool
                chmod(systool, 0o755)
                chmod(pathtool, 0o755)
            end
            @test JuliaC._macos_tool(tool; sysdir=sysdir, which=_ -> error("which should not be called")) == systool
            @test JuliaC._macos_tool(tool; sysdir=emptydir, which=_ -> pathtool) == pathtool
            @test JuliaC._macos_tool(tool; sysdir=emptydir, which=_ -> nothing) === nothing
        end

        mkpath(joinpath(emptydir, "codesign"))
        @test JuliaC._macos_tool("codesign"; sysdir=emptydir, which=_ -> "/fallback/codesign") == "/fallback/codesign"

        if Sys.isunix()
            withenv("PATH" => bindir) do
                for tool in ("codesign", "xattr")
                    @test JuliaC._macos_tool(tool; sysdir=sysdir) == joinpath(sysdir, tool)
                    @test JuliaC._macos_tool(tool; sysdir=emptydir) == joinpath(bindir, tool)
                end
            end
        end
    end
end
