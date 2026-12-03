"""
    Service(S, In::Type{<:Tuple}, Out::Type{<:Tuple})

A computation of type `S` isolated from its user, reached only by messages of the types of `In`, answering with
messages of the types of `Out`. The app defines `S(link)` (`link`: a `Link{Out,In}` to send replies on),
`receive!(s, msg)` for each type of `In`, `busy(s)::Bool` and `step!(s)` (bounded work; may `send` any number of
replies). Every type of `In` and `Out` must be concrete, distinct and encodable: checked here (`ArgumentError`),
natively too.
"""
struct Service{S, In<:Tuple, Out<:Tuple}
    function Service{S, In, Out}() where {S, In<:Tuple, Out<:Tuple}
        check_messages(In)
        check_messages(Out)
        new{S, In, Out}()
    end
end
Service(::Type{S}, ::Type{In}, ::Type{Out}) where {S, In<:Tuple, Out<:Tuple} = Service{S, In, Out}()

@generated function check_messages(::Type{Ts}) where {Ts}
    err = messages_error(Ts)
    err === nothing ? nothing : :(throw(ArgumentError($err)))
end

"The name of the computation of `service`: its type's module and name, `\"Module.Name\"`."
service_name(::Service{S}) where {S} = string(parentmodule(S), '.', nameof(S))

"One end of a connection: send messages of the types of `Send`, receive those of `Receive`; `T` the transport."
struct Link{Send<:Tuple, Receive<:Tuple, T}
    transport::T
end
Link{Send, Receive}(transport::T) where {Send, Receive, T} = Link{Send, Receive, T}(transport)

"""
    connect(service) -> Link{In,Out}

Start the computation, return the user's end. Natively: `S(link)` on a new task (`Threads.@spawn`, :default) running
the loop; in the browser: a Web Worker running the module compiled for `service`. Each call starts a new independent
computation. Loop: if !busy(s) wait for a message; deliver every arrived message in order by `receive!`; if busy(s)
`step!(s)` (natively then `yield()`); repeat. An exception stops it: the other end's `foreach_received` then throws
`ServiceFailed`.
"""
function connect end

"""
    send(link, msg)

Queue `msg` for the other end; never waits, never fails (also after the other end failed). Order kept; unbounded.
Natively `msg` itself is passed: do not mutate it after sending. A `msg` not of the link's types: `ArgumentError`.
"""
function send end

"""
    foreach_received(f, link) -> nothing

Call `f(msg)` with each message arrived since the last call, in order, as its concrete type; never waits. Once the
other end failed: after the messages it sent before failing, throws `ServiceFailed`, on this call and every later one.
"""
function foreach_received end

"`receive!(s, msg)` (app method): the computation `s` gets the message `msg`, one of its service's `In` types."
function receive! end

"`busy(s)::Bool` (app method): whether the computation `s` has work for `step!`."
function busy end

"`step!(s)` (app method): a bounded part of the work of the computation `s`; may `send` any number of replies."
function step! end

"The computation behind a link stopped with an exception; `message`: its `sprint(showerror, e)`."
struct ServiceFailed <: Exception
    message::String
end
Base.showerror(io::IO, e::ServiceFailed) = print(io, "ServiceFailed: ", e.message)

## native transport: channels of the message values

"Channels of a native connection, seen from one end: `to` the other end, `from` it."
struct Channels{A, B}
    to::Channel{A}
    from::Channel{B}
end

message_union(::Type{Ts}) where {Ts<:Tuple} = Union{fieldtypes(Ts)...}

function connect(::Service{S, In, Out}) where {S, In, Out}
    to = Channel{message_union(In)}(Inf)
    from = Channel{message_union(Out)}(Inf)
    Threads.@spawn :default run_service(S, Link{Out, In}(Channels(from, to)))
    Link{In, Out}(Channels(to, from))
end

function run_service(::Type{S}, link::Link{Out, In, <:Channels}) where {S, Out, In}
    inbox = link.transport.from
    try
        s = S(link)
        while true
            busy(s) || wait(inbox)
            while isready(inbox)
                with_concrete(m -> receive!(s, m), take!(inbox), In)
            end
            if busy(s)
                step!(s)
                yield()
            end
        end
    catch e
        close(link.transport.to, ServiceFailed(sprint(showerror, e)))
    end
end

function send(link::Link{Send, <:Tuple, <:Channels}, msg) where {Send}
    message_index(typeof(msg), Send)
    put!(link.transport.to, msg)
    nothing
end

function foreach_received(f::F, link::Link{<:Tuple, Receive, <:Channels}) where {F, Receive}
    from = link.transport.from
    deliver() = while isready(from)
        with_concrete(f, take!(from), Receive)
    end
    deliver()
    if !isopen(from)
        # closed only by the other end's failure, after its last message: deliver those, then rethrow the failure
        deliver()
        take!(from)
    end
    nothing
end
