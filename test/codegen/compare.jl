# Diff the code that a candidate revision generates against a reference revision.
# Each is a commit, a branch, a tag, or "." for the working tree.
#
#     julia test/codegen/compare.jl [REFERENCE [CANDIDATE]] [--summary FILE] [--code-diff FILE] [--case-diff FILE]
#
#     julia test/codegen/compare.jl                              # reference master, candidate the working tree
#     julia test/codegen/compare.jl v1.2.0                       # a release and the working tree
#     julia test/codegen/compare.jl refactor/golden_code refactor/bugfixes
#     julia test/codegen/compare.jl a1b2c3d e4f5a6b --summary FILE --code-diff FILE --case-diff FILE
#
# Both revisions generate the code of the candidate's cases, as defined in its `test/codegen/cases.jl`.
# The code diff compares that code, case by case; it diffs rendered code, not files of the repository, so it can't be applied as a patch.
# The case diff compares the candidate's case definitions with the reference's.
# Each goes to the file that `--code-diff` or `--case-diff` names, or else to stdout, in colour on a terminal.
# `--summary` appends a Markdown report (CI passes `$GITHUB_STEP_SUMMARY`), and `--help` prints this text.
#
# In GitHub Actions, the verdict is also an annotation, which says where to look when the code differs, and each revision's output is a group of the log.
# The exit status is 0 when the generated code is unchanged, 1 when it differs or the reference can't generate a case, and 2 when the comparison itself fails.
# `comparison.jl` says how each revision is rendered.

include(joinpath(@__DIR__, "comparison.jl"))
using .CodegenCompare: changed, ci, compare, summary, verdict, writecasediff, writecodediff

const OPTIONS = ("summary", "code-diff", "case-diff")

# In GitHub Actions, show `message` on the run's page and the pull request's check.
function annotate(level, message)
    ci() || return
    escaped = replace(message, "%" => "%25", "\r" => "%0D", "\n" => "%0A")
    println(stdout, "::", level, " title=Generated code::", escaped)
end

# Where to look when the generated code differs: the job summary, and the command that makes the same diff locally.
function wheretolook(c)
    rev(r) = r.commit === nothing ? "." : first(r.commit, 8)
    return "The job summary shows the diff, and `julia test/codegen/compare.jl $(rev(c.reference)) $(rev(c.candidate))` makes it locally."
end

# The comment at the top of this file.
usage() = join((replace(l, r"^# ?" => "") for l in Iterators.takewhile(startswith('#'), eachline(@__FILE__))), '\n')

function parse_args(args)
    revs = String[]
    opts = Dict{String,String}()
    i = 1
    while i ≤ length(args)
        a = args[i]
        if a == "--help"
            opts["help"] = ""
        elseif startswith(a, "--")
            name = a[3:end]
            name in OPTIONS || error("The option `$a` isn't known; see `--help`.")
            i < length(args) || error("The option `$a` needs a file.")
            opts[name] = args[i += 1]
        else
            push!(revs, a)
        end
        i += 1
    end
    length(revs) ≤ 2 || error("There can be at most two revisions, but $(length(revs)) were given.")
    return get(revs, 1, "master"), get(revs, 2, "."), opts
end

function main(args)
    reference, candidate, opts = parse_args(args)
    if haskey(opts, "help")
        println(usage())
        return 0
    end
    c = compare(reference, candidate)
    for (option, write) in (("code-diff", writecodediff), ("case-diff", writecasediff))
        # Without a case diff there is no file, so CI uploads no empty artifact.
        option == "case-diff" && c.casediff === nothing && continue
        if haskey(opts, option)
            open(io -> write(io, c), opts[option], "w")
        else
            write(stdout, c; color=stdout isa Base.TTY)
        end
    end
    println(stderr, verdict(c))
    annotate(changed(c) ? "error" : "notice", changed(c) ? verdict(c) * " " * wheretolook(c) : verdict(c))
    haskey(opts, "summary") && open(io -> summary(io, c), opts["summary"], "a")
    return changed(c) ? 1 : 0
end

status = try
    main(ARGS)
catch e
    e isa InterruptException && rethrow()
    message = "Error: " * sprint(showerror, e)
    println(stderr, message)
    annotate("error", message)
    2
end
exit(status)
