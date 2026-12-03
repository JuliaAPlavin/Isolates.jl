@testmodule Types begin
    @enum Color red green
    @enum Wide::UInt16 w1 = 1 w2 = 0x0203
    struct OptI8
        x::Union{Nothing,Int8}
    end
    struct Outer
        a::Tuple{Int8,Bool}
        b::@NamedTuple{s::String, c::UInt8}
    end
    struct Tree
        v::Int8
        kids::Vector{Tree}
    end
    # decoded without calling constructors
    struct Positive
        x::Int8
        Positive(x) = x > 0 ? new(x) : throw(DomainError(x))
    end
    mutable struct Mut
        x::Int
    end
    struct Abstract
        x::Real
    end
    struct Ping
        i::Int32
    end
end

@testitem "encode: hardcoded bytes" setup = [Types] begin
    using StructArrays: StructArray
    using .Types: Color, Wide, OptI8, Outer, Tree, Positive
    z(n) = zeros(UInt8, n)
    for (x, bytes) in [
        Int32(1) => UInt8[1, 0, 0, 0],
        Int8(-1) => UInt8[0xff],
        -2 => UInt8[0xfe; fill(0xff, 7)],
        0x0102 => UInt8[2, 1],
        typemax(UInt128) => fill(0xff, 16),
        1.5 => UInt8[z(6); 0xf8; 0x3f],
        1f0 => UInt8[0, 0, 0x80, 0x3f],
        Float16(1) => UInt8[0, 0x3c],
        true => UInt8[1],
        false => UInt8[0],
        'a' => UInt8[0, 0, 0, 0x61],            # Char: its UInt32 bits (UTF-8, first byte most significant)
        'é' => UInt8[0, 0, 0xa9, 0xc3],
        Types.green => UInt8[1, 0, 0, 0],
        Types.w2 => UInt8[3, 2],
        "ab" => UInt8[2; z(7); 0x61; 0x62],
        "" => z(8),
        "é" => UInt8[2; z(7); 0xc3; 0xa9],
        OptI8(nothing) => UInt8[0],
        OptI8(5) => UInt8[1, 5],
        Outer((1, true), (s = "x", c = 9)) => UInt8[1; 1; 1; z(7); 0x78; 9],
        (Int8(1), (Int8(2), "")) => UInt8[1; 2; z(8)],
        (a = 0x05, b = (c = true,)) => UInt8[5, 1],
        nothing => UInt8[],
        () => UInt8[],
        Int8[] => z(8),
        Int8[7, 8] => UInt8[2; z(7); 7; 8],
        Int8[1 2 3; 4 5 6] => UInt8[2; z(7); 3; z(7); 1; 4; 2; 5; 3; 6],
        [1.5, -2.0] => UInt8[2; z(7); z(6); 0xf8; 0x3f; z(7); 0xc0],
        [true, false] => UInt8[2; z(7); 1; 0],
        ['a', 'é'] => UInt8[2; z(7); 0; 0; 0; 0x61; 0; 0; 0xa9; 0xc3],
        zeros(Int8, 2, 0) => UInt8[2; z(7); z(8)],
        ["a", ""] => UInt8[2; z(7); 1; z(7); 0x61; z(8)],
        Union{Nothing,UInt8}[nothing, 3] => UInt8[2; z(7); 0; 1; 3],
        Tree(1, [Tree(2, Tree[])]) => UInt8[1; 1; z(7); 2; z(8)],
        Positive(3) => UInt8[3],
        StructArray(a = Int8[1, 2], b = [true, false]) => UInt8[2; z(7); 1; 2; 2; z(7); 1; 0],
        StructArray((Int8[1], [0x0203])) => UInt8[1; z(7); 1; 1; z(7); 3; 2],
    ]
        @test encode(x) == bytes
    end
end

@testitem "decode: round trips, inferred" setup = [Types] begin
    using StructArrays: StructArray
    using .Types: Color, Wide, OptI8, Outer, Tree, Positive
    for x in [
        Int32(-5), typemin(Int64), 0xab, typemax(Int128), Float16(-2.5), 1f-30, π, NaN, -0.0, Inf, true, false, 'x', '∀',
        Char(0x110000), reinterpret(Char, 0xff000000),   # invalid Chars round-trip as their bits
        Types.red, Types.w2, "", "héllo ∀", String(UInt8[0xff, 0xfe]),   # invalid UTF-8 too
        OptI8(nothing), OptI8(-1), Outer((-1, false), (s = "s", c = 0xff)), Positive(1),
        (), nothing, (1, "a", (2.0, (b = 'c',))), (a = 1, b = (c = [1.0, NaN],)),
        Int[], [1, 2], [1.0 2.0; 3.0 4.0], rand(Float32, 2, 3, 4), zeros(0, 3), [[1], Int[], [2, 3]], ["a", "", "c"],
        Union{Nothing,String}[nothing, "x"], [OptI8(1), OptI8(nothing)], [nothing, nothing],
        StructArray(a = [1, 2], b = ["x", "yz"]), StructArray(a = Int8[], b = String[]),
        StructArray(x = StructArray(p = [1, 2], q = [3.0, 4.0]), y = [true, false]),
        StructArray(a = [1 2; 3 4], b = [1.0 2.0; 3.0 4.0]),
    ]
        @test isequal(@inferred(decode(typeof(x), encode(x))), x)
        @test Isolates.encoded_size(x) == length(encode(x))
    end
    t = Tree(1, [Tree(2, Tree[]), Tree(3, [Tree(4, Tree[])])])
    @test decode(Tree, encode(t)).kids[2].kids[1].v == 4
    # a value declared Union{Nothing,T}
    @test decode(Union{Nothing,Int8}, UInt8[0]) === nothing
    @test decode(Union{Nothing,Int8}, UInt8[1, 5]) === Int8(5)
    @test decode(Union{Nothing,String}, UInt8[1; 1; zeros(7); 0x61]) == "a"
    # any AbstractVector of bytes, any indexing
    b = [0xee; encode((Int16(-2), "x")); 0xee]
    @test decode(Tuple{Int16,String}, view(b, 2:lastindex(b)-1)) == (-2, "x")
    @test decode(Int8, reshape(UInt8[7], 1)) === Int8(7)
    # arrays of numbers, Bools and Chars (copied as memory) from contiguous bytes or any others
    for x in [[1.5, -2.0, NaN], rand(Float32, 3, 4), [true, false, true], ['a', '∀'], Int16[]]
        padded = [0xee; encode(x); 0xee]
        @test isequal(decode(typeof(x), view(padded, 2:lastindex(padded)-1)), x)
        @test isequal(decode(typeof(x), view(padded, 2:1:lastindex(padded)-1)), x)
    end
end

@testitem "codec errors" setup = [Types] begin
    using StructArrays: StructArray
    using .Types: Color, Mut, Abstract, Positive
    z(n) = zeros(UInt8, n)
    for (T, bytes, text) in [
        (Int32, UInt8[1, 2, 3], "input of 3 bytes ends within a value: 4 bytes needed at byte 1"),
        (Tuple{Int8,Int32}, UInt8[1, 2], "input of 2 bytes ends within a value: 4 bytes needed at byte 2"),
        (Int8, UInt8[1, 2], "input of 2 bytes has 1 bytes left over"),
        (Nothing, UInt8[0], "input of 1 bytes has 1 bytes left over"),
        (Bool, UInt8[2], "a Bool encoded as the byte 2"),
        (Union{Nothing,Int8}, UInt8[3, 1], "a Bool encoded as the byte 3"),
        (Color, UInt8[2, 0, 0, 0], "invalid value for Enum Color: 2"),
        (String, UInt8[5; z(7); 0x61], "size (5,) beyond the 1 bytes left"),
        (String, fill(0xff, 8), "negative size (-1,)"),
        (Vector{Int16}, UInt8[2; z(7); 1; 0; 2], "size (2,) beyond the 3 bytes left"),
        (Vector{Bool}, UInt8[3; z(7); 1; 0; 7], "a Bool encoded as the byte 7"),
        (Matrix{Int8}, UInt8[fill(0xff, 7); 0x7f; fill(0xff, 7); 0x7f],
         "size (9223372036854775807, 9223372036854775807) beyond the 0 bytes left"),
        (Vector{Tuple{}}, UInt8[0xff; z(6); 0x80], "negative size (-9223372036854775553,)"),
        (typeof(StructArray(a = Int8[], b = Int8[])), UInt8[1; z(7); 1; z(8)], "all component arrays must have the same shape"),
    ]
        @test_throws ArgumentError(text) decode(T, bytes)
    end
    # a count of zero-byte elements is bounded by nothing but its sign
    @test length(decode(Vector{Nothing}, encode(fill(nothing, 10^12)))) == 10^12
    # constructors are not called: a Positive(0) cannot come from encoding, its bytes decode as they are
    @test decode(Positive, UInt8[0]).x == 0

    for (T, text) in [
        (Mut, "$Mut: a mutable type"),
        (Abstract, "$Abstract contains Real: not a concrete type"),
        (Vector{Any}, "Vector{Any} contains Any: not a concrete type"),
        (Union{Nothing,Real}, "Union{Nothing, Real}: not a concrete type after Nothing"),
        (Union{Int8,String}, "Union{Int8, String}: not a concrete type"),
        (Tuple{Mut}, "$(Tuple{Mut}) contains $Mut: a mutable type"),
        (Symbol, "Symbol: a mutable type"),
        (Ptr{UInt8}, "Ptr{UInt8}: a primitive type that is not a number, Bool, Char or enum"),
        (Base.RefValue{Int}, "Base.RefValue{Int64}: a mutable type"),
        (Dict{Int,Int}, "Dict{Int64, Int64}: a mutable type"),
    ]
        @test_throws ArgumentError(text) decode(T, UInt8[])
    end
    @test_throws ArgumentError("$Mut: a mutable type") encode(Mut(1))
    @test_throws ArgumentError("Vector{Any} contains Any: not a concrete type") encode(Any[1])
    @test_throws ArgumentError("Symbol: a mutable type") encode(:a)
end

@testitem "frames" setup = [Types] begin
    using Isolates: encode_frame, decode_frame, message_index, with_concrete
    using .Types: Ping, OptI8
    Ts = Tuple{OptI8, Ping, String}
    @test (@inferred message_index(Ping, Ts)) === Int32(2)
    @test_throws ArgumentError("Int8 is not one of the message types $Ts") message_index(Int8, Ts)
    @test encode_frame(Ping(5), Ts) == [2, 0, 0, 0, 5, 0, 0, 0]
    @test encode_frame("a", Ts) == [3, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0x61]
    @test encode_frame(OptI8(nothing), Ts) == [1, 0, 0, 0, 0]
    for x in [OptI8(nothing), OptI8(2), Ping(-1), "xyz"]
        @test decode_frame(identity, Ts, encode_frame(x, Ts)) == x
        @test decode_frame(m -> typeof(m), Ts, encode_frame(x, Ts)) === typeof(x)
    end
    @test_throws ArgumentError("frame of message kind 4 of 3") decode_frame(identity, Ts, UInt8[4, 0, 0, 0])
    @test_throws ArgumentError("frame of message kind -1 of 3") decode_frame(identity, Ts, UInt8[0xff, 0xff, 0xff, 0xff])
    # kind 0: a failure, its text
    @test_throws ServiceFailed("boom ∀") decode_frame(identity, Ts, UInt8[0; 0; 0; 0; 8; zeros(7); codeunits("boom ∀")])
    @test_throws ArgumentError("input of 13 bytes has 1 bytes left over") decode_frame(identity, Ts, UInt8[0; 0; 0; 0; zeros(8); 1])
    @test_throws ArgumentError("input of 6 bytes has 1 bytes left over") decode_frame(identity, Ts, UInt8[1, 0, 0, 0, 0, 0])
    @test_throws ArgumentError decode_frame(identity, Ts, UInt8[2, 0])

    # each call with the concrete type, from a value inferred as Any
    xs = Any[Ping(1), "s", OptI8(nothing)]
    @test map(x -> with_concrete(typeof, x, Ts), xs) == [Ping, String, OptI8]
    @test (@inferred with_concrete(x -> sizeof(typeof(x)), xs[1], Tuple{Ping, OptI8})) == 4
    @test_throws ArgumentError("Int64 is not one of the message types") with_concrete(identity, 1, Ts)
end
