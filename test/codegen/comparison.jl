# Comparing the generated code of two revisions
# =============================================
#
# A revision is a commit, a branch, a tag, or "." for the working tree.
# The candidate is compared against the reference.
# Both revisions generate the cases in the candidate's `cases.jl`, so a difference in their code is a change in Automa, not in the cases.
# Comparing them takes these steps, one function each:
#
# 1. `resolve` finds the commit a name refers to, looking at the remotes' branches too, as a fresh clone has only those.
# 2. `checkout` puts the commit in a temporary `git worktree`; the working tree is used as it is.
# 3. `render` renders the cases in a new Julia process, in an environment that develops the checkout's Automa:
#    the revision's Automa runs the cases, and this checkout's `render.jl` prints the code, so every revision is printed the same way.
#    The reference may lack API that a case uses; then that case's error is kept, and the case can't be compared.
# 4. `diff` diffs the two directories of rendered code, case by case.
#
# `compare` does all four, and also diffs the candidate's case definitions, `cases.jl`, against the reference's own.
# `writecodediff`, `writecasediff` and `summary` write the result, `verdict` sums it up, and `changed` says whether the generated code differs.

module CodegenCompare

const ROOT = dirname(dirname(@__DIR__))
const WRITE = joinpath(@__DIR__, "write.jl")
const CASES = joinpath("test", "codegen", "cases.jl")

# A diff longer than this is cut in the summary; the whole code diff or case diff has all of it.
const MAXLINES = 400

struct Revision
    name::String
    # The commit, or `nothing` for the working tree.
    commit::Union{Nothing,String}
end

# The repository's page on GitHub, when running in GitHub Actions.
function github(path)
    server, repo = get(ENV, "GITHUB_SERVER_URL", ""), get(ENV, "GITHUB_REPOSITORY", "")
    return isempty(server) || isempty(repo) ? nothing : "$server/$repo/$path"
end

"""
    label(r::Revision; link=false)

The revision's name and short hash, in Markdown.
A revision named by its hash needs only the short hash.
With `link`, the hash links to the commit on GitHub, when running in GitHub Actions.
"""
function label(r::Revision; link=false)
    r.commit === nothing && return "the working tree"
    short = "`$(r.commit[1:8])`"
    url = link ? github("commit/" * r.commit) : nothing
    hash = url === nothing ? short : "[$short]($url)"
    return startswith(r.commit, r.name) ? hash : "`$(r.name)` ($hash)"
end

# The label without Markdown, for the log.
plainlabel(r::Revision) = replace(label(r), "`" => "")

function commitof(rev)
    out = IOBuffer()
    ok = success(pipeline(`git -C $ROOT rev-parse --verify --quiet $(rev * "^{commit}")`; stdout=out, stderr=devnull))
    return ok ? chomp(String(take!(out))) : nothing
end

"""
    resolve(rev)::Revision

The commit that `rev` names, or the working tree for `"."`.
A name that isn't a local branch, tag or commit is looked up as a branch of `origin`, then of `upstream`.
"""
function resolve(rev::AbstractString)
    rev == "." && return Revision(".", nothing)
    for candidate in (rev, "origin/$rev", "upstream/$rev")
        commit = commitof(candidate)
        commit === nothing || return Revision(rev, commit)
    end
    error("There is no commit, branch or tag named `$rev`.")
end

"""
    checkout(f, rev::Revision)

Call `f` with the path of a checkout of `rev`, which is removed afterwards.
"""
function checkout(f, rev::Revision)
    rev.commit === nothing && return f(ROOT)
    dir = mktempdir()
    run(`git -C $ROOT worktree add --detach --quiet $dir $(rev.commit)`)
    try
        return f(dir)
    finally
        run(`git -C $ROOT worktree remove --force $dir`)
    end
end

"""
    casesfile(rev::Revision)

The path of a copy of `rev`'s `cases.jl`, which outlives `rev`'s checkout, or `nothing` if `rev` has none.
"""
function casesfile(rev::Revision)
    if rev.commit === nothing
        path = joinpath(ROOT, CASES)
        return isfile(path) ? path : nothing
    end
    text = IOBuffer()
    # Git names paths with `/` on every system.
    ok = success(pipeline(`git -C $ROOT show $(rev.commit):test/codegen/cases.jl`; stdout=text, stderr=devnull))
    ok || return nothing
    path, io = mktemp()
    write(io, take!(text))
    close(io)
    return path
end

# The error that a rendering process printed.
struct RenderError <: Exception
    message::String
end

Base.showerror(io::IO, e::RenderError) = print(io, e.message)

# The error message in a process's output, without the stack trace.
function errormessage(output)
    lines = split(output, '\n')
    i = something(findfirst(l -> startswith(l, "ERROR:"), lines), max(1, length(lines) - 20))
    j = something(findnext(l -> startswith(lstrip(l), "Stacktrace:"), lines, i), length(lines) + 1)
    return strip(join(lines[i:j-1], '\n'))
end

ci() = get(ENV, "GITHUB_ACTIONS", "") == "true"

"""
    render(rev::Revision, dir, cases=casesfile(rev); title="Generating the code of ...")

Write the code that `rev` generates for each case in the file `cases` to `dir`, as `<case>.jl`.
`cases` may be another revision's; without one, `rev` renders nothing.
The process's output goes to stderr, or, in GitHub Actions, to a group of the log named `title`.
Throws a `RenderError` if the process fails.
"""
function render(rev::Revision, dir, cases=casesfile(rev); title="Generating the code of $(plainlabel(rev))")
    mkpath(dir)
    cases === nothing && return
    checkout(rev) do path
        project = mktempdir()
        code = """
            using Pkg
            Pkg.activate($(repr(project)); io=devnull)
            Pkg.develop(path=$(repr(path)); io=devnull)
            empty!(ARGS); append!(ARGS, [$(repr(dir)), $(repr(cases))])
            include($(repr(WRITE)))
            """
        # A fresh load path, so the process doesn't inherit a test environment's.
        # Windows separates its entries with `;`.
        env = copy(ENV)
        env["JULIA_LOAD_PATH"] = join(["@", "@stdlib"], Sys.iswindows() ? ';' : ':')
        delete!(env, "JULIA_PROJECT")
        output = IOBuffer()
        ok = success(pipeline(setenv(`$(Base.julia_cmd()) --startup-file=no -e $code`, env); stderr=output))
        # Paths in the temporary checkout are shown relative to it, so errors are short and the same on every run.
        text = replace(String(take!(output)), joinpath(path, "") => "")
        if ci()
            println(stdout, "::group::", title)
            print(stdout, text)
            println(stdout, "::endgroup::")
        else
            print(stderr, text)
        end
        ok || throw(RenderError(errormessage(text)))
    end
end

struct CaseDiff
    name::String
    added::Int
    removed::Int
    lines::Vector{String}
end

# The diff of files `a` and `b`, either of which may be missing, or `nothing` if they are the same.
# `name` titles the diff, and `path` heads its files.
function filediff(a, b, name; path=name)
    a, b = isfile(a) ? a : "/dev/null", isfile(b) ? b : "/dev/null"
    text = read(ignorestatus(`git diff --no-index --no-color --histogram $a $b`), String)
    lines = split(chomp(text), '\n'; keepempty=false)
    i = findfirst(l -> startswith(l, "@@"), lines)
    i === nothing && return nothing
    body = lines[i:end]
    return CaseDiff(name,
        count(l -> startswith(l, '+'), body),
        count(l -> startswith(l, '-'), body),
        ["--- reference/$path", "+++ candidate/$path", body...])
end

casename(file) = first(splitext(file))

# The rendered code of each case in `dir`, and the error of each case that failed.
codefiles(dir) = filter(endswith(".jl"), readdir(dir))
errors(dir) = [casename(f) => read(joinpath(dir, f), String) for f in readdir(dir) if endswith(f, ".err")]

"""
    diff(a, b)::Vector{CaseDiff}

The diff of each case's code that changed, was added or was removed between directories `a` and `b`.
"""
function diff(a, b)
    diffs = (filediff(joinpath(a, n), joinpath(b, n), n) for n in sort!(collect(union(codefiles(a), codefiles(b)))))
    return CaseDiff[d for d in diffs if d !== nothing]
end

# Render like `render`, but return the error message of a failed process instead of throwing it, and leave `dir` empty.
function tryrender(rev, dir, cases; title)
    try
        render(rev, dir, cases; title)
        return nothing
    catch e
        e isa RenderError || rethrow()
        foreach(f -> rm(joinpath(dir, f)), readdir(dir))
        return e.message
    end
end

struct Comparison
    reference::Revision
    candidate::Revision
    # The file name of each of the candidate's cases, which both revisions generate.
    cases::Vector{String}
    # Why the reference couldn't generate any of them, if it failed before generating a case.
    error::Union{Nothing,String}
    # Each case the reference couldn't generate, with its error.
    failed::Vector{Pair{String,String}}
    # Each case whose code the two revisions generate differently.
    codediffs::Vector{CaseDiff}
    # The candidate's code of each case that can't be compared, for the whole code diff.
    uncompareddiffs::Vector{CaseDiff}
    # How the candidate's `cases.jl` differs from the reference's own.
    reference_has_cases::Bool
    casediff::Union{Nothing,CaseDiff}
    added::Vector{String}
    removed::Vector{String}
end

ncases(c::Comparison) = length(c.cases)

"""
    changed(c::Comparison)

Whether the reference generates different code from the candidate's, or can't generate some of the cases.
A change to the cases themselves doesn't count.
"""
changed(c::Comparison) = c.error !== nothing || !isempty(c.failed) || !isempty(c.codediffs)

"""
    compare(reference, candidate)::Comparison

Generate the candidate's cases with both revisions, and diff the candidate's code against the reference's.
"""
function compare(reference::AbstractString, candidate::AbstractString)
    reference, candidate = resolve(reference), resolve(candidate)
    cases = casesfile(candidate)
    cases === nothing && error(label(candidate), " has no `", CASES, "`, so there are no cases to compare.")
    dir = mktempdir()
    a, b = joinpath(dir, "reference"), joinpath(dir, "candidate")
    render(candidate, b, cases; title="Generating the candidate's code: $(plainlabel(candidate))")
    own_failures = errors(b)
    isempty(own_failures) || error(label(candidate), " can't generate its own cases: ", listcases(first.(own_failures)), ".")
    err = tryrender(reference, a, cases; title="Generating the reference's code: $(plainlabel(reference))")
    err === nothing || println(stderr, label(reference), " can't generate any of the candidate's cases:\n", err)
    failed = errors(a)
    isempty(failed) || println(stderr, label(reference), " can't generate ", length(failed), " of the candidate's cases.")
    # A case the reference failed has no code to diff against.
    codediffs = diff(a, b)
    nocode = Set(casename.(codefiles(b))) ∩ Set(first.(failed))
    err === nothing || union!(nocode, casename.(codefiles(b)))
    uncompareddiffs = filter(d -> casename(d.name) in nocode, codediffs)
    codediffs = filter(d -> !(casename(d.name) in nocode), codediffs)
    # How the case definitions changed: the diff of `cases.jl`, and the cases the reference's own definitions have or lack.
    own = casesfile(reference)
    casediff = filediff(something(own, "/dev/null"), cases, "cases.jl"; path="test/codegen/cases.jl")
    added, removed = String[], String[]
    if own !== nothing && casediff !== nothing
        c = joinpath(dir, "reference-cases")
        owncases = tryrender(reference, c, own; title="Generating the reference's own cases: $(plainlabel(reference))")
        if owncases === nothing
            names, others = unique(casename.(readdir(b))), unique(casename.(readdir(c)))
            added, removed = setdiff(names, others), setdiff(others, names)
        else
            println(stderr, label(reference), " can't generate its own cases, so the case definitions it lacks or adds aren't known:\n", owncases)
        end
    end
    return Comparison(reference, candidate, codefiles(b), err, failed, codediffs, uncompareddiffs, own !== nothing, casediff, added, removed)
end

"""
    verdict(c::Comparison)::String

The result of the comparison, in a sentence or two.
"""
function verdict(c::Comparison)
    n, ref = ncases(c), label(c.reference)
    text = if c.error !== nothing
        "$ref can't generate any of the $n cases."
    else
        ndiffs, nfailed = length(c.codediffs), length(c.failed)
        if nfailed == 0
            ndiffs == 0 ? "The generated code of all $n cases is unchanged." : "$ndiffs of $n cases generate different code."
        else
            rest = ndiffs == 0 ? "the code of the other $(n - nfailed) is unchanged" : "$ndiffs of the other $(n - nfailed) generate different code"
            "$ref can't generate $nfailed of $n cases, and $rest."
        end
    end
    if !c.reference_has_cases
        text *= " $ref has no case definitions."
    elseif c.casediff !== nothing
        text *= " The case definitions differ from the reference's."
    end
    return text
end

function writelines(io, d::CaseDiff, color)
    for l in d.lines
        if !color
            println(io, l)
        elseif startswith(l, "---") || startswith(l, "+++")
            printstyled(io, l, '\n'; bold=true)
        elseif startswith(l, "@@")
            printstyled(io, l, '\n'; color=:cyan)
        elseif startswith(l, '+')
            printstyled(io, l, '\n'; color=:green)
        elseif startswith(l, '-')
            printstyled(io, l, '\n'; color=:red)
        else
            println(io, l)
        end
    end
end

"""
    writecodediff(io, c::Comparison; color=false)

Write the diff of the code of each case.
Its files are the rendered code, not files of the repository, so it can't be applied as a patch.
"""
writecodediff(io, c::Comparison; color=false) = foreach(d -> writelines(io, d, color), [c.codediffs; c.uncompareddiffs])

"""
    writecasediff(io, c::Comparison; color=false)

Write the diff of the case definitions, `cases.jl`, if they differ.
"""
writecasediff(io, c::Comparison; color=false) = c.casediff === nothing || writelines(io, c.casediff, color)

# A collapsed diff, cut at `MAXLINES`.
function details(io, d::CaseDiff; title=casename(d.name), kind="code")
    println(io, "<details><summary><code>", title, "</code> +", d.added, " −", d.removed, "</summary>\n\n```diff")
    foreach(l -> println(io, l), d.lines[1:min(end, MAXLINES)])
    println(io, "```")
    length(d.lines) > MAXLINES && println(io, "\n", length(d.lines) - MAXLINES, " more lines are in the whole ", kind, " diff.")
    println(io, "\n</details>\n")
end

listcases(files) = join(("`" * casename(f) * "`" for f in files), ", ")

# Each error, after the cases that fail with it.
function errorblocks(io, failed)
    bymessage = Dict{String,Vector{String}}()
    foreach(((n, m),) -> push!(get!(bymessage, m, String[]), n), failed)
    for (m, ns) in sort!(collect(bymessage); by=p -> first(last(p)))
        println(io, listcases(ns), ":\n\n```\n", m, "\n```\n")
    end
end

"""
    summary(io, c::Comparison)

Write a Markdown report of the comparison: its outcome and verdict, then the comparison of the generated code, then the comparison of the case definitions.
"""
function summary(io, c::Comparison)
    ref = label(c.reference; link=true)
    outcome = changed(c) ? "fails" : "passes"
    println(io, "**The comparison of ", ref, " with ", label(c.candidate; link=true), " ", outcome, ".** ", verdict(c), "\n")

    println(io, "### Generated code comparison\n")
    println(io, "This compares the code that each revision's Automa generates for the ", ncases(c), " cases in the candidate's case definitions, `", CASES, "`.")
    println(io, "Any difference, or a case the reference can't generate, fails the comparison.\n")
    if c.error !== nothing
        println(io, ref, " can't generate any of them:\n\n```\n", c.error, "\n```\n")
        println(io, "The cases are ", listcases(c.cases), ".\n")
    else
        diffs = Dict(casename(d.name) => d for d in c.codediffs)
        failed = Set(first.(c.failed))
        println(io, "| Case | Status | + | − |\n|---|---|---:|---:|")
        for n in casename.(c.cases)
            if n in failed
                println(io, "| `", n, "` | can't be compared | | |")
            elseif haskey(diffs, n)
                println(io, "| `", n, "` | changed | ", diffs[n].added, " | ", diffs[n].removed, " |")
            else
                println(io, "| `", n, "` | unchanged | | |")
            end
        end
        println(io)
        if !isempty(c.failed)
            println(io, ref, " can't generate ", length(c.failed), " of the cases, so they can't be compared.\n")
            errorblocks(io, c.failed)
        end
        foreach(d -> details(io, d), c.codediffs)
    end

    println(io, "### Case comparison\n")
    println(io, "This compares the candidate's case definitions, `", CASES, "`, with the reference's.")
    println(io, "It doesn't affect whether the comparison passes.\n")
    if !c.reference_has_cases
        println(io, ref, " has no case definitions.\n")
    elseif c.casediff === nothing
        println(io, "The case definitions are unchanged.\n")
    else
        isempty(c.added) || println(io, "These cases are new: ", listcases(c.added), ".\n")
        isempty(c.removed) || println(io, "These cases were removed: ", listcases(c.removed), ".\n")
        details(io, c.casediff; title="cases.jl", kind="case")
    end
end

end # module
