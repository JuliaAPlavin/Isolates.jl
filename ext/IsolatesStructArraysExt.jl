module IsolatesStructArraysExt

using StructArrays: StructArray, components
import Isolates: encode!, decode!
using Isolates: Reader

# as its components; rebuilt by its constructor, which checks that they agree in shape
encode!(b::Vector{UInt8}, x::StructArray) = encode!(b, components(x))
decode!(r::Reader, ::Type{T}) where {E, N, C, T<:StructArray{E,N,C}} = StructArray{E,N,C}(decode!(r, C))::T

end
