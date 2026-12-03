"""
Computations isolated from their user, reached only by typed messages: natively a task fed by channels, in the
browser a Web Worker (extension `IsolatesWasmPagesExt`) fed by encoded messages. See `Service`, `connect`, `encode`.
"""
module Isolates

export encode, decode

include("codec.jl")
include("messages.jl")

end
