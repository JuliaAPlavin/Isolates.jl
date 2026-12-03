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

"""
    service_name(service) -> String

The name of `service`'s computation, distinct for every type `S` (type parameters included), and a name of a file (of
its Web Worker's module): `S` written out fully qualified (`type_string`), with every byte but ASCII letters, digits and
`.` written as `_` and its two uppercase hex digits. `SynchrayWeb.RenderSession{SynchrayWeb.WebGPUDevice}` →
`SynchrayWeb.RenderSession_7BSynchrayWeb.WebGPUDevice_7D`. A constant: generated.
"""
@generated service_name(::Service{S}) where {S} = escape_name(type_string(S))

"""
`T` written out: a type by its module path and name, then its parameters in braces, comma-separated; a union as
`Union{...}` of its members; a type variable by its name; another parameter value by `repr`, inside its type's
name and parentheses unless an `Int64`, `Float64`, `Bool`, `Char`, `Symbol`, `nothing` or `String`. Independent of what is
visible where it is printed.
"""
function type_string(@nospecialize(T))
    T isa TypeVar && return string(T.name)
    T isa Core.TypeofVararg &&
        return string("Vararg{", type_string(T.T), isdefined(T, :N) ? string(',', type_string(T.N)) : "", '}')
    if T isa UnionAll
        B = Base.unwrap_unionall(T)
        B isa DataType && B.name.wrapper === T && return name_string(B.name)
        return string(type_string(T.body), " where ", type_string(T.var))
    end
    T isa Union && return string("Union{", join(map(type_string, Base.uniontypes(T)), ','), '}')
    T isa DataType || return value_string(T)
    isempty(T.parameters) && !(T <: Tuple) ? name_string(T.name) :
        string(name_string(T.name), '{', join(map(type_string, T.parameters), ','), '}')
end

# literals of these types are of their type; other values carry it
value_string(@nospecialize(x)) =
    x isa Union{Int64, Float64, Bool, Char, Symbol, Nothing, String} ? repr(x) : string(type_string(typeof(x)), '(', repr(x), ')')

name_string(n::Core.TypeName) = join([fullname(n.module)...; n.name], '.')

escape_name(s::String) = join(map(codeunits(s)) do b
    c = Char(b)
    isascii(c) && (isletter(c) || isdigit(c) || c == '.') ? string(c) : string('_', uppercase(string(b; base = 16, pad = 2)))
end)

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

"""
The loop of a computation of type `S`, at the service's end `link` of its connection, natively and in the browser:
`serve!` repeated. An exception stops it: the user's end then gets the `ServiceFailed`. The transport gives
`wait_message(link)`, `between_steps(link)` and `stop(link, text)`.
"""
function run_service(::Type{S}, link::Link) where {S}
    try
        s = S(link)
        while true
            serve!(s, link)
        end
    catch e
        stop(link, sprint(showerror, e))
    end
end

"""
One turn of the loop of the computation `s`: if not `busy`, wait for a message; deliver every arrived message by
`receive!`; if `busy`, `step!`, then let other work run. A function of its own, returning every turn: a WebAssembly
engine runs a call in the code it had when called (no on-stack replacement), so the work of a loop that never returns
gets optimized code only in calls of its own.
"""
@noinline function serve!(s, link::Link)
    busy(s) || wait_message(link)
    foreach_received(m -> receive!(s, m), link)
    if busy(s)
        step!(s)
        between_steps(link)
    end
    nothing
end

wait_message(link::Link{<:Tuple, <:Tuple, <:Channels}) = wait(link.transport.from)
between_steps(::Link{<:Tuple, <:Tuple, <:Channels}) = yield()
stop(link::Link{<:Tuple, <:Tuple, <:Channels}, text::String) = close(link.transport.to, ServiceFailed(text))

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

## browser (extension IsolatesWasmPagesExt, with WasmPages)

"""
    web_page_part() -> WasmPages.Part

The part of a page's main module that lets it `connect` to services: each in a Web Worker running the module
`web_worker(service)` built next to it.
"""
function web_page_part end

"""
    web_worker(service, parts::WasmPages.Part...) -> WasmPages.WasmModule

The module of `service`'s Web Worker, named `service_name(service)`, with `parts` (what the computation needs beyond
Isolates, e.g. its own imports). It runs the computation's loop as natively, suspended while it waits for a message
and between steps (WebAssembly JavaScript Promise Integration).
"""
function web_worker end
