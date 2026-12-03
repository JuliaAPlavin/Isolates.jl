"""
Computations isolated from their user, reached only by typed messages: natively a task fed by channels, in the
browser a Web Worker (extension `IsolatesWasmPagesExt`) fed by encoded messages. See `Service`, `connect`, `encode`.
"""
module Isolates

export Service, Link, connect, send, foreach_received, receive!, busy, step!, ServiceFailed, encode, decode

include("codec.jl")
include("messages.jl")
include("service.jl")

end
