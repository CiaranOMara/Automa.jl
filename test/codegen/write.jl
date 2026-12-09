# Write the rendered code of every case, one file per case:
#
#     julia --project test/codegen/write.jl DIR [CASES]
#
# CASES is a `cases.jl` (default: the one beside this script), so `compare.jl` can render another revision's cases the same way.
# A case that fails to generate gets `<case>.err`, holding its error, instead of `<case>.jl`, and the other cases are still written.

using Automa

const DIR = ARGS[1]
const CASES = length(ARGS) ≥ 2 ? ARGS[2] : joinpath(@__DIR__, "cases.jl")

include(joinpath(@__DIR__, "render.jl"))
include(CASES)
using .CodegenRender: render
using .CodegenCases: cases

# The start of an error's message, which is enough to say why a case failed.
# Automa's files are shown relative to its directory, which is temporary in a comparison.
function message(e)
    lines = split(replace(sprint(showerror, e), joinpath(pkgdir(Automa), "") => ""), '\n')
    return join(lines[1:min(end, 10)], '\n')
end

mkpath(DIR)
for (name, f) in cases()
    code = try
        # A `cases.jl` from before cases were generated one by one holds the code itself.
        render(f isa Function ? f() : f)
    catch e
        msg = message(e)
        println(stderr, "The case `", name, "` failed to generate:\n", msg)
        write(joinpath(DIR, name * ".err"), msg)
        continue
    end
    write(joinpath(DIR, name * ".jl"), code)
end
