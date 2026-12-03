# The type is the schema (README, "Wire format"). Encoders and decoders are generated per type from its layout, so
# they compile without runtime dispatch; types are checked once, when `encode`, `decode` or `Service` is generated.

const Bits = Union{Base.BitInteger, Base.IEEEFloat, Bool, Char}

# arrays of `Bits` are copied as their memory, which is the encoding on a little-endian host (as WebAssembly)
@assert ENDIAN_BOM == 0x04030201 "Isolates' encoding needs a little-endian host"

unsigned_of(::Type{T}) where {T} = unsigned_of(Val(sizeof(T)))
unsigned_of(::Val{1}) = UInt8
unsigned_of(::Val{2}) = UInt16
unsigned_of(::Val{4}) = UInt32
unsigned_of(::Val{8}) = UInt64
unsigned_of(::Val{16}) = UInt128

## type rules (run in generators only)

"`V` of a declared type `Union{Nothing,V}`, else `nothing`."
function optional_part(@nospecialize(D))
    D isa Union || return nothing
    D.a === Nothing ? D.b : D.b === Nothing ? D.a : nothing
end

"Why values declared of type `D` cannot be encoded, or `nothing`."
function declared_error(@nospecialize(D), seen::Vector{Any} = Any[])
    V = something(optional_part(D), D)
    isconcretetype(V) || return string(D, ": not a concrete type", V === D ? "" : " after Nothing")
    concrete_error(V, seen)
end

function concrete_error(@nospecialize(T), seen::Vector{Any})
    (T <: Bits || T <: Enum || T === String) && return nothing
    T <: Array && return contained_error(T, declared_error(eltype(T), seen))
    isprimitivetype(T) && return string(T, ": a primitive type that is not a number, Bool, Char or enum")
    ismutabletype(T) && return string(T, ": a mutable type")
    isstructtype(T) || return string(T, ": not a struct")
    any(S -> S === T, seen) && return nothing
    push!(seen, T)
    for i in 1:fieldcount(T)
        err = declared_error(fieldtype(T, i), seen)
        err === nothing || return contained_error(T, err)
    end
    nothing
end

contained_error(@nospecialize(T), err) = err === nothing ? nothing : string(T, " contains ", err)

"Fewest bytes a value declared of type `D` encodes to."
function min_bytes_of(@nospecialize(D))
    optional_part(D) === nothing || return 1
    D <: Bits && return sizeof(D)
    D <: Enum && return sizeof(Base.Enums.basetype(D))
    D === String && return 8
    D <: Array && return 8 * ndims(D)
    sum(i -> min_bytes_of(fieldtype(D, i)), 1:fieldcount(D); init = 0)
end

codec_check(@nospecialize(D)) = (err = declared_error(D); err === nothing ? nothing : :(throw(ArgumentError($err))))

## encoding

"""
    encode(x) -> Vector{UInt8}

The bytes of `x`, its type being the schema (README, "Wire format"). Types that cannot be encoded: `ArgumentError`.
"""
@generated encode(x) = something(codec_check(x), :(encode!(sizehint!(UInt8[], encoded_size(x)), x)))

"""
The number of bytes `x` encodes to. (Typed `Int` where it recurses into the parts of `x`: inference gives up on the
recursion of nested types.)
"""
encoded_size(x::Bits) = sizeof(x)
encoded_size(x::Enum) = sizeof(Base.Enums.basetype(typeof(x)))
encoded_size(s::String) = 8 + ncodeunits(s)
encoded_size(a::Array{<:Bits}) = 8 * ndims(a) + sizeof(a)
encoded_size(a::Array{T}) where {T} = 8 * ndims(a) + sum(x -> encoded_size_declared(x, T)::Int, a; init = 0)
@generated encoded_size(x::T) where {T} =
    Expr(:call, :+, 0, (:(encoded_size_declared(getfield(x, $i), $(fieldtype(T, i)))::Int) for i in 1:fieldcount(T))...)

@generated function encoded_size_declared(x, ::Type{D}) where {D}
    V = optional_part(D)
    V === nothing ? :(encoded_size(x)) : :(x === nothing ? 1 : 1 + encoded_size(x::$V))
end

function encode!(b::Vector{UInt8}, x::Bits)
    u = reinterpret(unsigned_of(typeof(x)), x)
    i = length(b)
    resize!(b, i + sizeof(u))
    for k in 1:sizeof(u)
        b[i+k] = (u >> (8 * (k - 1))) % UInt8
    end
    b
end
encode!(b::Vector{UInt8}, x::Enum) = encode!(b, Integer(x))
encode!(b::Vector{UInt8}, s::String) = append!(encode!(b, Int64(ncodeunits(s))), codeunits(s))
function encode!(b::Vector{UInt8}, a::Array{<:Bits})
    foreach(n -> encode!(b, Int64(n)), size(a))
    i = length(b)
    resize!(b, i + sizeof(a))
    GC.@preserve a b unsafe_copyto!(pointer(b, i + 1), Ptr{UInt8}(pointer(a)), sizeof(a))
    b
end
function encode!(b::Vector{UInt8}, a::Array{T}) where {T}
    foreach(n -> encode!(b, Int64(n)), size(a))
    for x in a
        encode_declared!(b, x, T)
    end
    b
end
@generated function encode!(b::Vector{UInt8}, x::T) where {T}
    something(codec_check(T),
              Expr(:block, (:(encode_declared!(b, getfield(x, $i), $(fieldtype(T, i)))) for i in 1:fieldcount(T))..., :b))
end

@generated function encode_declared!(b::Vector{UInt8}, x, ::Type{D}) where {D}
    V = optional_part(D)
    V === nothing ? :(encode!(b, x)) : :(x === nothing ? encode!(b, false) : encode!(encode!(b, true), x::$V))
end

## decoding

"Bytes read from `pos` on."
mutable struct Reader{V<:AbstractVector{UInt8}}
    const bytes::V
    pos::Int
end
Reader(bytes::AbstractVector{UInt8}) = Reader(bytes, firstindex(bytes))

remaining(r::Reader) = lastindex(r.bytes) - r.pos + 1

function take_range!(r::Reader, n::Int)
    n <= remaining(r) ||
        throw(ArgumentError(string("input of ", length(r.bytes), " bytes ends within a value: ", n, " bytes needed at byte ",
                                   r.pos - firstindex(r.bytes) + 1)))
    range = r.pos:r.pos+n-1
    r.pos += n
    range
end

"The whole value: no bytes left over."
function finish(r::Reader, x)
    remaining(r) == 0 ||
        throw(ArgumentError(string("input of ", length(r.bytes), " bytes has ", remaining(r), " bytes left over")))
    x
end

"""
    decode(::Type{T}, bytes::AbstractVector{UInt8}) -> T

The `T` whose bytes (`encode`) are `bytes`. Short input, leftover bytes, a Bool byte > 1, an enum value not of the enum,
a length beyond the input: `ArgumentError`; so are types that cannot be encoded.
"""
@generated decode(::Type{T}, bytes::AbstractVector{UInt8}) where {T} =
    something(codec_check(T), :((r = Reader(bytes); finish(r, decode_declared!(r, T)))))

function decode!(r::Reader, ::Type{T}) where {T<:Bits}
    U = unsigned_of(T)
    range = take_range!(r, sizeof(U))
    u = zero(U)
    for k in 0:sizeof(U)-1
        u |= U(r.bytes[range[k+1]]) << (8k)
    end
    T === Bool && u > 0x01 && throw(ArgumentError(string("a Bool encoded as the byte ", u)))
    reinterpret(T, u)
end
decode!(r::Reader, ::Type{T}) where {T<:Enum} = T(decode!(r, Base.Enums.basetype(T)))
decode!(r::Reader, ::Type{String}) = String(r.bytes[take_range!(r, decode_count!(r, 1))])
function decode!(r::Reader, ::Type{Array{T,N}}) where {T<:Bits,N}
    dims = ntuple(_ -> decode!(r, Int64), Val(N))
    a = Array{T,N}(undef, check_count(r, dims, sizeof(T)))
    range = take_range!(r, sizeof(a))
    # (Bools checked in the input, whose other bits a Bool does not keep; `maximum` vectorizes)
    T === Bool && maximum(view(r.bytes, range); init = 0x00) > 0x01 &&
        throw(ArgumentError(string("a Bool encoded as the byte ", r.bytes[range[findfirst(>(0x01), view(r.bytes, range))]])))
    copy_bytes!(a, r.bytes, range)
    a
end
function decode!(r::Reader, ::Type{Array{T,N}}) where {T,N}
    dims = ntuple(_ -> decode!(r, Int64), Val(N))
    a = Array{T,N}(undef, check_count(r, dims, min_bytes(T)))
    for i in eachindex(a)
        a[i] = decode_declared!(r, T)
    end
    a
end
"Bytes `range` of `bytes` copied into the memory of `a`."
copy_bytes!(a::Array, bytes::Union{DenseVector{UInt8}, Base.FastContiguousSubArray{UInt8, 1, <:DenseVector{UInt8}}}, range) =
    GC.@preserve a bytes unsafe_copyto!(Ptr{UInt8}(pointer(a)), pointer(bytes, first(range)), length(range))
copy_bytes!(a::Array, bytes::AbstractVector{UInt8}, range) = copyto!(reinterpret(UInt8, vec(a)), view(bytes, range))

@generated function decode!(r::Reader, ::Type{T}) where {T}
    err = codec_check(T)
    err === nothing || return err
    names = [Symbol(:x, i) for i in 1:fieldcount(T)]
    Expr(:block, (:($x = decode_declared!(r, $(fieldtype(T, i)))) for (i, x) in enumerate(names))..., Expr(:new, T, names...))
end

@generated function decode_declared!(r::Reader, ::Type{D}) where {D}
    V = optional_part(D)
    V === nothing ? :(decode!(r, D)) : :(decode!(r, Bool) ? decode!(r, $V) : nothing)
end

@generated min_bytes(::Type{D}) where {D} = min_bytes_of(D)

"A count read from `r`, of elements of at least `m` bytes each."
decode_count!(r::Reader, m::Int) = only(check_count(r, (decode!(r, Int64),), m))

"`dims` (sizes of an array of elements of at least `m` bytes each) as `Int`s, if the rest of the input can hold them."
function check_count(r::Reader, dims::NTuple{N,Int64}, m::Int) where {N}
    any(<(0), dims) && throw(ArgumentError(string("negative size ", dims)))
    if m > 0 && !any(iszero, dims)
        budget = remaining(r) ÷ m
        for d in dims
            d <= budget || throw(ArgumentError(string("size ", dims, " beyond the ", remaining(r), " bytes left")))
            budget ÷= d
        end
    end
    map(Int, dims)
end
