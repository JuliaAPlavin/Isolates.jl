@testmodule Parity begin
    using Isolates
    using Isolates: encode_frame, decode_frame
    using StructArrays: StructArray

    @enum Kind::UInt8 alpha = 1 beta = 7
    struct Inner
        x::Union{Nothing,Int8}
        y::Tuple{Float32,Char}
    end
    struct Msg
        k::Kind
        inner::Inner
        nt::@NamedTuple{s::String, v::Vector{Int16}}
        m::Matrix{Float64}
        o::Union{Nothing,String}
    end
    struct Ping
        i::Int64
    end
    const Frames = Tuple{Ping, Msg}

    const FIXTURES = (
        Int32(1), -2, 0xfe, 1.5, Float32(-0.25), Float16(3), true, 'é', typemin(Int128), beta, "ab", "",
        Inner(nothing, (1f0, 'x')), Inner(Int8(-3), (NaN32, '∀')),
        Msg(beta, Inner(Int8(5), (2f0, 'a')), (s = "héllo", v = Int16[1, -2, 3]), [1.0 2.0 3.0; 4.0 5.0 6.0], "end"),
        Msg(alpha, Inner(nothing, (0f0, 'b')), (s = "", v = Int16[]), zeros(0, 2), nothing),
        [nothing, 0x0102, nothing], ["a", "bc", ""], fill(Int8(1), 2, 0, 3), (1, (2.0, "x"), (a = true,)),
        StructArray(a = [1, 2], b = ["x", "yz"]),
        [true, false, true], ['a', '∀'], Float32[1.5 -2; 0 NaN],
    )
    const FRAMED = (Ping(-7), FIXTURES[15])
    const BAD = (UInt8[1, 2, 3], UInt8[1, 0, 0, 0, 9])

    post(b::Vector{UInt8}) = ccall((:post, "parity"), Cvoid, (Ptr{UInt8}, Csize_t), b, length(b))
    function input()
        b = Vector{UInt8}(undef, ccall((:input_length, "parity"), Int64, ()))
        ccall((:input, "parity"), Cvoid, (Ptr{UInt8}, Csize_t), b, length(b))
        b
    end

    # entries (`Val` a ghost argument: none in Wasm) and the bytes they post natively, given their input
    encode_fixture(::Val{i}) where {i} = post(encode(FIXTURES[i]))
    decode_fixture(::Val{i}) where {i} = post(encode(decode(typeof(FIXTURES[i]), input())))
    encode_framed(::Val{i}) where {i} = post(encode_frame(FRAMED[i], Frames))
    decode_framed() = decode_frame(m -> post(encode(m)), Frames, input())
    function decode_error()
        try
            decode(Int32, input())
            post(UInt8[])
        catch e
            post(Vector{UInt8}(sprint(showerror, e)))
        end
    end
end

@testitem "Wasm: encode, decode and frames compiled by WasmCodegen give native bytes (Node)" setup = [Parity] begin
    using WasmCodegen: WasmCodegen, Entry, Config
    using NodeJS_24_jll: node
    using Isolates: encode_frame
    using .Parity: FIXTURES, FRAMED, BAD, Frames

    # (entry, input, native output)
    cases = [
        [(Entry(Parity.encode_fixture, (Val{i},); name = "encode_$i"), UInt8[], encode(x)) for (i, x) in enumerate(FIXTURES)];
        [(Entry(Parity.decode_fixture, (Val{i},); name = "decode_$i"), encode(x), encode(x)) for (i, x) in enumerate(FIXTURES)];
        [(Entry(Parity.encode_framed, (Val{i},); name = "encode_frame_$i"), UInt8[], encode_frame(x, Frames))
         for (i, x) in enumerate(FRAMED)];
        [(Entry(Parity.decode_framed, (); name = "decode_frame"), encode_frame(x, Frames), encode(x)) for x in FRAMED];
        [(Entry(Parity.decode_error, (); name = "decode_error"), b, Vector{UInt8}(sprint(showerror, ArgumentError(text))))
         for (b, text) in zip(BAD, ["input of 3 bytes ends within a value: 4 bytes needed at byte 1",
                                    "input of 5 bytes has 1 bytes left over"])];
    ]

    c = WasmCodegen.compile(unique(first.(cases)); config = Config(import_libraries = ["parity"]))
    dir = mktempdir()
    write(joinpath(dir, "m.wasm"), c.bytes)
    write(joinpath(dir, "calls.txt"), join((string(e.name, ' ', bytes2hex(b)) for (e, b, _) in cases), '\n'))
    write(joinpath(dir, "run.mjs"), """
    import fs from 'node:fs';
    import { instantiate } from $(repr(WasmCodegen.JS_HOST));
    let out, inp;
    const { instance } = await instantiate(fs.readFileSync($(repr(joinpath(dir, "m.wasm")))), {
      imports: (host) => ({ parity: {
        post: (p, n) => { out = host.bytes(p, n).slice(); },
        input_length: () => BigInt(inp.length),
        input: (p, n) => { host.bytes(p, n).set(inp); },
      } }),
    });
    const hex = (b) => Buffer.from(b).toString('hex');
    for (const line of fs.readFileSync($(repr(joinpath(dir, "calls.txt"))), 'utf8').split('\\n')) {
      const [name, h] = line.split(' ');
      inp = Buffer.from(h, 'hex'); out = undefined;
      instance.exports[name]();
      console.log(hex(out));
    }
    """)
    got = hex2bytes.(readlines(`$(node()) $(joinpath(dir, "run.mjs"))`))
    @test got == last.(cases)
end
