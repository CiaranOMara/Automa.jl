# Code generation cases
# =====================
#
# A fixed set of machines, actions and contexts, whose generated code `compare.jl` diffs between two revisions.
# Both revisions of a comparison generate the candidate's copy of this file, so a case may use the candidate's API.

module CodegenCases

using Automa

const STRATEGIES = [
    "table" => () -> CodeGenContext(generator=:table),
    "goto" => () -> CodeGenContext(generator=:goto),
]

has_precond(machine) = any(
    !isempty(e.precond) for s in Automa.traverse(machine.start) for (e, _) in s.edges
)

logging_actions(machine) = Dict{Symbol,Expr}(
    a => :(push!(logger, $(QuoteNode(a)))) for a in Automa.machine_names(machine)
)

const MACHINES = [
    "fasta" => let
        header = onexit!(onenter!(re"[a-z]+", :enter_header), :exit_header)
        seq = onexit!(re"[ACGT]+", :seq)
        record = onexit!(re">" * header * re"\n" * rep1(seq * re"\n"), :record)
        rep(record)
    end,
    "all_final" => onall!(rep(re"a" | re"bc"), :all) * onfinal!(opt(re"d"), :final),
    "numbers" => rep(onenter!(re"[0-9]+", :number) * re"," * rep(re" ")),
    "precond" => let
        r = re"[a-z]+"
        precond!(r, :ok)
        rep(r * re" ")
    end,
    "tsv" => let
        name = onexit!(onenter!(re"[^\t\r\n]+", :mark), :name)
        field = onexit!(onenter!(re"[^\t\r\n]+", :mark), :field)
        nameline = name * rep('\t' * name)
        record = onexit!(field * rep('\t' * field), :record)
        nameline * re"\r?\n" * record * rep(re"\r?\n" * record) * rep(re"\r?\n")
    end,
    "unicode" => rep1(re"αβ" | re"[0-9]+"),
]

# Actions with pseudomacros, to show their expansion.
const ESCAPE = let
    machine = compile(rep(onexit!(re"[a-z]+", :word) * re" "))
    actions = Dict{Symbol,Expr}(:word => quote
        nwords += 1
        nwords == 2 && @escape
    end)
    (machine, actions)
end

const TOKENS = [re"[A-Za-z_][0-9A-Za-z_!]*!", re"\(", re"\)", re",", re"abc", re"\"", re"[\t\f ]+"]

"""
    cases()::Vector{Pair{String,Any}}

The cases of the corpus, as `name => f`, where `f()` generates the case's code.
Each case is generated on its own, so a revision that can't generate one can still generate the others.
"""
function cases()
    out = Pair{String,Any}[]
    for (mname, regex) in MACHINES
        machine = compile(regex)
        actions = logging_actions(machine)
        if has_precond(machine)
            actions[:ok] = Expr(:block, true)
        end
        for (sname, ctx) in STRATEGIES
            sname == "table" && has_precond(machine) && continue
            push!(out, "$(mname)_$(sname)" => () -> generate_code(ctx(), machine, actions))
        end
    end
    for (sname, ctx) in STRATEGIES
        machine, actions = ESCAPE
        push!(out, "escape_$(sname)" => () -> generate_code(ctx(), machine, actions))
    end
    regex = last(MACHINES[findfirst(p -> first(p) == "tsv", MACHINES)])
    push!(out, "validator_table" => () -> generate_buffer_validator(:v, regex; goto=false))
    push!(out, "validator_goto" => () -> generate_buffer_validator(:v, regex; goto=true))
    push!(out, "io_validator_table" => () -> generate_io_validator(:v, regex; goto=false))
    push!(out, "io_validator_goto" => () -> generate_io_validator(:v, regex; goto=true))
    push!(out, "tokenizer_table" => () -> make_tokenizer(TOKENS; goto=false))
    push!(out, "tokenizer_goto" => () -> make_tokenizer(TOKENS; goto=true))
    let (machine, actions) = ESCAPE
        actions = merge(actions, Dict{Symbol,Expr}(:word => quote
            @mark
            n = @relpos(p)
            m = @abspos(n)
            nwords += 1
        end))
        for (sname, ctx) in STRATEGIES[1:2]
            push!(out, "reader_$(sname)" => () -> generate_reader(
                :r, machine; context=ctx(), actions=actions,
                initcode=:(nwords = 0), loopcode=:(@setbuffer), returncode=:(return @markpos),
            ))
        end
    end
    return out
end

end # module
