# Rendering generated code for review
# ===================================
#
# `render` prints an `Expr` as Julia source that is short to read and stable to diff.
# It drops line numbers, splices nested blocks, chains `else if` into `elseif`, numbers gensyms by first appearance, and stands in a call for each table, machine and other object.
# Both revisions of a comparison are rendered with the same Julia, so the output need not agree between Julia versions.

module CodegenRender

using Automa
using SHA: sha1

export render

"""
    render(ex)::String

`ex` as Julia source, without line numbers, gensym counters or the contents of tables.
"""
function render(ex)
    ex = clean(ex, Dict{Symbol,Symbol}())
    buf = IOBuffer()
    # Print types as seen from Automa, whichever module calls this.
    print(IOContext(buf, :module => Automa), ex)
    println(buf)
    return String(take!(buf))
end

# The first 16 hex digits of the SHA-1 of an array's bytes.
digest(a::AbstractArray) = bytes2hex(sha1(reinterpret(UInt8, vec(collect(a)))))[1:16]

isgensym(s::Symbol) = startswith(String(s), "##")

# `##name#123` becomes `name_g1`, and `##123` becomes `g1`, numbered by first appearance.
function rename(s::Symbol, names)
    get!(names, s) do
        stem = split(String(s)[3:end], '#')[1]
        n = "g$(length(names) + 1)"
        Symbol(isempty(stem) || all(isdigit, stem) ? n : "$(stem)_$(n)")
    end
end

clean(x, names) = x
clean(x::Symbol, names) = isgensym(x) ? rename(x, names) : x
clean(x::QuoteNode, names) = QuoteNode(clean(x.value, names))
clean(x::AbstractRange, names) = x
clean(x::AbstractArray, names) = Expr(:call, :table, typeof(x), size(x), digest(x))
clean(x::Automa.Machine, names) = Expr(:call, :Machine, x.n_states)

function clean(ex::Expr, names)
    if ex.head === :macrocall
        # The second argument is the macro call's line number.
        return Expr(:macrocall, clean(ex.args[1], names), nothing, (clean(a, names) for a in ex.args[3:end])...)
    end
    args = Any[]
    for a in ex.args
        a isa LineNumberNode && continue
        a = clean(a, names)
        if ex.head === :block && a isa Expr && a.head === :block
            append!(args, a.args)
        else
            push!(args, a)
        end
    end
    if ex.head in (:if, :elseif) && length(args) == 3
        # `else if` becomes `elseif`.
        other = args[3]
        if other isa Expr && other.head === :block && length(other.args) == 1
            other = other.args[1]
        end
        if other isa Expr && other.head === :if
            args[3] = Expr(:elseif, other.args...)
        end
    end
    return Expr(ex.head, args...)
end

end # module
