module TestIterate

using Automa
using Test

# An iterator of bytes that isn't a vector, whose `iterate(data, p)` gives the byte at position `p`, so that the machine reads it with the generic `skip_while`.
struct Bytes
    data::Vector{UInt8}
end
Base.iterate(b::Bytes, p::Int=1) = p > length(b.data) ? nothing : (b.data[p], p + 1)

# An iterator that reads its source a few bytes at a time, as a buffered reader does, with a method of `skip_while` of its own.
mutable struct Chunked
    source::Vector{UInt8}
    data::Vector{UInt8}
    nfills::Int
end
Chunked(source) = Chunked(source, UInt8[], 0)
function fill!(c::Chunked)
    n = length(c.data)
    n == length(c.source) && return false
    append!(c.data, view(c.source, n+1:min(n + 3, length(c.source))))
    c.nfills += 1
    return true
end
function Base.iterate(c::Chunked, p::Int=1)
    while p > length(c.data)
        fill!(c) || return nothing
    end
    return c.data[p], p + 1
end
function Automa.skip_while(f, c::Chunked, p::Int)
    while true
        p = Automa.skip_while(f, c.data, p)
        p ≤ length(c.data) && return p
        fill!(c) || return p
    end
end

const GOTO = CodeGenContext(generator=:goto)
const ITERATE = CodeGenContext(generator=:goto, iterate=true)
const SKIP = CodeGenContext(generator=:goto, iterate=true, skip=true)

const REGEXES = [
    # FASTA, with runs that loop to themselves
    let
        header = onexit!(onenter!(re"[a-z]+", :enter_header), :exit_header)
        seq = onexit!(re"[ACGT]+", :seq)
        record = onexit!(re">" * header * re"\n" * rep1(seq * re"\n"), :record)
        rep(record)
    end => "ACGT>ab\n",
    # Actions on every byte, and at the end of the input
    onall!(rep(re"a" | re"bc"), :all) * onfinal!(opt(re"d"), :final) => "abcd",
    # A machine that ends in many states
    rep(onenter!(re"[0-9]+", :number) * re"," * rep(re" ")) => "0123456789, x",
    # Preconditions
    let
        r = re"[a-z]+"
        precond!(r, :ok)
        rep(r * re" ")
    end => "ab ",
]

for (i, (regex, _)) in enumerate(REGEXES)
    machine = compile(regex)
    for (name, ctx) in [(:goto, GOTO), (:iterate, ITERATE), (:skip, SKIP)]
        actions = Automa.debug_actions(machine)
        for (k, v) in collect(actions)
            if k == :ok
                actions[k] = :(push!(logger, :ok); true)
            end
        end
        @eval $(Symbol(:run_, name, :_, i))(data) = begin
            logger = Symbol[]
            $(generate_init_code(ctx, machine))
            $(generate_exec_code(ctx, machine, actions))
            return cs, p, logger
        end
    end
end

# A deterministic generator of positions in an alphabet, without Random.
mutable struct XorShift
    x::UInt64
end
function next!(r::XorShift, n::Int)
    r.x ⊻= r.x << 13; r.x ⊻= r.x >> 7; r.x ⊻= r.x << 17
    return Int(r.x % UInt64(n)) + 1
end

@testset "Iterate generator" begin
    rng = XorShift(0x9e3779b97f4a7c15)
    for (i, (regex, alphabet)) in enumerate(REGEXES)
        run_goto = getfield(@__MODULE__, Symbol(:run_goto_, i))
        run_iterate = getfield(@__MODULE__, Symbol(:run_iterate_, i))
        run_skip = getfield(@__MODULE__, Symbol(:run_skip_, i))
        nsame = 0
        for len in [0:10; 30:35; 100], _ in 1:200
            data = UInt8[codeunits(alphabet)[next!(rng, ncodeunits(alphabet))] for _ in 1:len]
            expected = run_goto(data)
            same = all(r -> r == expected, (
                run_iterate(data), run_iterate(Bytes(data)), run_iterate(Chunked(data)),
                run_skip(data), run_skip(Bytes(data)), run_skip(Chunked(data)),
            ))
            nsame += same
            same || @test run_iterate(data) == expected
        end
        @test nsame == 18 * 200
    end
    # Valid inputs with long runs, which the skipping states skip.
    fasta(n) = Vector{UInt8}(">ab\n" * "ACGT"^n * "\n" * ">c\n" * "A"^n * "\n")
    for n in [1, 7, 8, 9, 100, 1000]
        expected = run_goto_1(fasta(n))
        @test expected[1] == 0
        for data in (fasta(n), Bytes(fasta(n)), Chunked(fasta(n)), codeunits(String(fasta(n))))
            @test run_iterate_1(data) == expected
            @test run_skip_1(data) == expected
        end
    end
end

@testset "Iterate code" begin
    machine = compile(re"[a-z]+\n" * rep(re"[0-9]+"))
    @eval validate_goto(data) = ($(generate_code(GOTO, machine)); cs)
    @eval validate_skip(data) = ($(generate_code(SKIP, machine)); cs)
    for s in ["abc\n", "abc\n123", "x\n" * "9"^1000]
        @test validate_skip(codeunits(s)) == validate_goto(s) == 0
        @test validate_skip(Chunked(collect(codeunits(s)))) == 0
    end
    # The errors are those of the goto code.
    for s in ["abc\nx", "ab", "", "1", "a"^200 * "1"]
        message(f, data) = try f(data); "" catch e; sprint(showerror, e) end
        expected = message(validate_goto, s)
        @test !isempty(expected)
        @test message(validate_skip, codeunits(s)) == expected
        @test message(validate_skip, Chunked(collect(codeunits(s)))) == expected
    end

    # @escape stops the machine after the byte, with `p` at the next byte.
    machine = compile(rep(onexit!(re"[a-z]+", :word) * re" "))
    actions = Dict(:word => quote
        nwords += 1
        nwords == 2 && @escape
    end)
    @eval function second_word_end(data)
        nwords = 0
        $(generate_init_code(SKIP, machine))
        $(generate_exec_code(SKIP, machine, actions))
        return cs, p
    end
    @test second_word_end(codeunits("ab cd ef ")) == (1, 7)
    @test second_word_end(Chunked(collect(codeunits("ab cd ef ")))) == (1, 7)
end

@testset "skip_while" begin
    digit(b) = (b >= UInt8('0')) & (b <= UInt8('9'))
    for n in [0, 1, 31, 32, 33, 64, 100], tail in ["", "x", "x1"]
        s = "9"^n * tail
        expected = n + 1
        @test Automa.skip_while(digit, codeunits(s), 1) == expected
        @test Automa.skip_while(digit, collect(codeunits(s)), 1) == expected
        @test Automa.skip_while(digit, Bytes(collect(codeunits(s))), 1) == expected
        @test Automa.skip_while(digit, codeunits(s), length(s) + 1) == length(s) + 1
    end
    @test_throws ArgumentError Automa.skip_while(digit, UInt8[], 0)
end

@testset "Iterate context" begin
    @test_throws ArgumentError CodeGenContext(iterate=true)
    @test_throws ArgumentError CodeGenContext(generator=:goto, skip=true)
    @test_throws ArgumentError generate_reader(:read_it, compile(re"a"); context=ITERATE)
    ctx = CodeGenContext(generator=:goto, iterate=true)
    @test ctx.iterate && !ctx.skip
    @test !GOTO.iterate && !GOTO.skip
end

end # module
