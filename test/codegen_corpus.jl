module TestCodegenCorpus

using Automa
using Test

include(joinpath(@__DIR__, "codegen", "cases.jl"))
include(joinpath(@__DIR__, "codegen", "render.jl"))
include(joinpath(@__DIR__, "codegen", "comparison.jl"))
using .CodegenCases: cases
using .CodegenRender: render
using .CodegenCompare: CodegenCompare

@testset "Code generation cases" begin
    all_cases = [name => f() for (name, f) in cases()]
    @test allunique(first.(all_cases))
    @test all(!isempty(render(ex)) for (_, ex) in all_cases)

    # A comparison renders each revision in its own process, so another process must render the same code.
    here, there = mktempdir(), mktempdir()
    for (name, ex) in all_cases
        write(joinpath(here, name * ".jl"), render(ex))
    end
    CodegenCompare.render(CodegenCompare.resolve("."), there)
    @test isempty(CodegenCompare.errors(there))
    @test isempty(CodegenCompare.diff(here, there))
end

end # module
