# Messages of a `Tuple` type `Ts` of message types: each by its concrete type, so that every call resolves statically
# (also where a message is inferred as a union too large to split, or as `Any`).

"Why `Ts` cannot be the message types of a service, or `nothing`."
function messages_error(@nospecialize(Ts))
    Ts isa DataType && !Base.isvatuple(Ts) || return string(Ts, ": not a Tuple type of fixed length")
    for T in fieldtypes(Ts)
        isconcretetype(T) || return string("message type ", T, ": not a concrete type")
        err = declared_error(T)
        err === nothing || return string("message type ", err)
    end
    allunique(fieldtypes(Ts)) || return string(Ts, ": a message type twice")
    nothing
end

"The 1-based position of `T` in the `Tuple` type `Ts`, as an `Int32`."
@generated function message_index(::Type{T}, ::Type{Ts}) where {T, Ts<:Tuple}
    k = findfirst(S -> S === T, fieldtypes(Ts))
    k === nothing ? :(throw(ArgumentError(string($T, " is not one of the message types ", $Ts)))) : Int32(k)
end

"`f(x)` with `x` as its own type among those of the `Tuple` type `Ts`."
function with_concrete(f::F, x, ::Type{Ts}) where {F, Ts<:Tuple}
    Ts === Tuple{} && throw(ArgumentError(string(typeof(x), " is not one of the message types")))
    x isa fieldtype(Ts, 1) && return f(x::fieldtype(Ts, 1))
    with_concrete(f, x, Base.tuple_type_tail(Ts))
end

"The frame of `msg`, one of the types of `Ts`: `encode((k, msg))`, `k` its type's `message_index` in `Ts`."
encode_frame(msg, ::Type{Ts}) where {Ts<:Tuple} = encode((message_index(typeof(msg), Ts), msg))

"""
`f(msg)` of the frame `bytes` of a message of one of the types of `Ts`; a failure frame (kind 0, the failure's text):
throws `ServiceFailed`.
"""
function decode_frame(f::F, ::Type{Ts}, bytes::AbstractVector{UInt8}) where {F, Ts<:Tuple}
    r = Reader(bytes)
    k = decode!(r, Int32)
    k == 0 && throw(ServiceFailed(finish(r, decode!(r, String))))
    1 <= k <= fieldcount(Ts) || throw(ArgumentError(string("frame of message kind ", k, " of ", fieldcount(Ts))))
    decode_kind(f, r, k, Ts)
end

function decode_kind(f::F, r::Reader, k::Int32, ::Type{Ts}) where {F, Ts<:Tuple}
    k == 1 && return f(finish(r, decode_declared!(r, fieldtype(Ts, 1))))
    decode_kind(f, r, k - Int32(1), Base.tuple_type_tail(Ts))
end
decode_kind(f, r::Reader, k::Int32, ::Type{Tuple{}}) = throw(ArgumentError("frame of no message kind"))
