@testmodule Services begin
    using Isolates
    import Isolates: receive!, busy, step!

    "Messages arrived and replies, until the other end fails (`ServiceFailed` returned) or `n` arrived (`nothing`)."
    function received(link; n = typemax(Int), timeout = 60)
        msgs = Any[]
        t0 = time()
        while length(msgs) < n
            try
                foreach_received(m -> push!(msgs, m), link)
            catch e
                e isa ServiceFailed || rethrow()
                return msgs, e
            end
            time() - t0 < timeout || error("timed out with $(length(msgs)) messages")
            sleep(0.001)
        end
        msgs, nothing
    end

    struct Ping
        i::Int
    end
    struct Pong
        i::Int
    end
    struct Step
        n::Int
        received::Vector{Int}   # the Pings received since the step before
    end
    Base.:(==)(a::Step, b::Step) = a.n == b.n && a.received == b.received

    "Replies to each Ping with a Pong in its next step."
    mutable struct Echo
        const link::Link{Tuple{Pong}, Tuple{Ping}}
        const pending::Vector{Int}
    end
    Echo(link) = Echo(link, Int[])
    receive!(s::Echo, m::Ping) = push!(s.pending, m.i)
    busy(s::Echo) = !isempty(s.pending)
    step!(s::Echo) = foreach(i -> send(s.link, Pong(popfirst!(s.pending))), 1:min(7, length(s.pending)))
    const ECHO = Service(Echo, Tuple{Ping}, Tuple{Pong})

    struct Start
        steps::Int
    end
    "`steps` steps, each signalling `ENTERED` and waiting for the test's go-ahead on `GATE`, then replying the Pings
    received since the step before, then three Pongs."
    mutable struct Gated
        const link::Link{Tuple{Step, Pong}, Tuple{Start, Ping}}
        steps::Int
        done::Int
        received::Vector{Int}
    end
    const GATE = Channel{Nothing}(Inf)
    const ENTERED = Channel{Nothing}(Inf)
    Gated(link) = Gated(link, 0, 0, Int[])
    receive!(s::Gated, m::Start) = (s.steps += m.steps)
    receive!(s::Gated, m::Ping) = push!(s.received, m.i)
    busy(s::Gated) = s.done < s.steps
    function step!(s::Gated)
        put!(ENTERED, nothing)
        take!(GATE)
        s.done += 1
        send(s.link, Step(s.done, copy(s.received)))
        empty!(s.received)
        foreach(i -> send(s.link, Pong(10s.done + i)), 1:3)
    end
    const GATED = Service(Gated, Tuple{Start, Ping}, Tuple{Step, Pong})

    "Replies `Pong(1)`, `Pong(2)`, then fails: in `S(link)` if `Where` is `:construct`, else as its `Kind` message says."
    struct Kind
        where::Int8   # 1: receive!, 2: step!
    end
    mutable struct Failing{Where}
        const link::Link{Tuple{Pong}, Tuple{Kind}}
        failing::Bool
    end
    function Failing{Where}(link) where {Where}
        send(link, Pong(1))
        send(link, Pong(2))
        Where === :construct && error("failed in S(link)")
        Failing{Where}(link, false)
    end
    function receive!(s::Failing, m::Kind)
        m.where == 1 && throw(DomainError(m.where, "failed in receive!"))
        s.failing = true
    end
    busy(s::Failing) = s.failing
    step!(s::Failing) = (send(s.link, Pong(3)); throw(ArgumentError("failed in step!")))
end

@testitem "Service checks its message types" setup = [Services] begin
    mutable struct MutMsg
        x::Int
    end
    struct AbstractMsg
        x::Real
    end
    using .Services: Ping, Pong, Echo
    @test Service(Echo, Tuple{Ping}, Tuple{Pong}) isa Service{Echo, Tuple{Ping}, Tuple{Pong}}
    @test Service(Echo, Tuple{}, Tuple{}) isa Service
    for (In, Out, text) in [
        (Tuple{MutMsg}, Tuple{Pong}, "message type $MutMsg: a mutable type"),
        (Tuple{Ping}, Tuple{Pong, AbstractMsg}, "message type $AbstractMsg contains Real: not a concrete type"),
        (Tuple{Ping, Vector{Any}}, Tuple{}, "message type Vector{Any} contains Any: not a concrete type"),
        (Tuple{Real}, Tuple{}, "message type Real: not a concrete type"),
        (Tuple{Union{Nothing,Ping}}, Tuple{}, "message type Union{Nothing, $Ping}: not a concrete type"),
        (Tuple{Ping, Ping}, Tuple{}, "$(Tuple{Ping, Ping}): a message type twice"),
        (Tuple{Vararg{Ping}}, Tuple{}, "$(Tuple{Vararg{Ping}}): not a Tuple type of fixed length"),
    ]
        @test_throws ArgumentError(text) Service(Echo, In, Out)
        @test_throws ArgumentError(text) Service{Echo, In, Out}()
    end
end

@testitem "native service: 1000 messages in order, both ways" setup = [Services] begin
    using .Services: ECHO, Ping, Pong, Echo, received
    link = @inferred connect(ECHO)
    @test link isa Link{Tuple{Ping}, Tuple{Pong}}
    @test (@inferred foreach_received(identity, link)) === nothing
    for i in 1:1000
        @test (@inferred send(link, Ping(i))) === nothing
    end
    msgs, failure = received(link; n = 1000)
    @test failure === nothing
    @test msgs == Pong.(1:1000)
    @test_throws ArgumentError("$Pong is not one of the message types $(Tuple{Ping})") send(link, Pong(1))
end

@testitem "native service: arrivals while busy are delivered before the next step!; several replies per step" setup = [Services] begin
    using .Services: GATED, GATE, ENTERED, Start, Ping, Pong, Step, received
    link = connect(GATED)
    send(link, Start(3))
    take!(ENTERED)   # in step 1
    send(link, Ping(1))
    send(link, Ping(2))
    put!(GATE, nothing)
    take!(ENTERED)   # in step 2
    put!(GATE, nothing)
    take!(ENTERED)   # in step 3
    send(link, Ping(3))
    put!(GATE, nothing)
    msgs, _ = received(link; n = 12)
    @test msgs == [Step(1, Int[]), Pong.(11:13)..., Step(2, [1, 2]), Pong.(21:23)..., Step(3, Int[]), Pong.(31:33)...]
    send(link, Start(1))
    take!(ENTERED)
    put!(GATE, nothing)
    @test received(link; n = 4)[1] == [Step(4, [3]), Pong.(41:43)...]
end

@testitem "native service: failure in S(link), receive!, step! → ServiceFailed after earlier replies, again later" setup = [Services] begin
    using .Services: Failing, Kind, Pong, received
    for (Where, msg, text) in [
        (:construct, nothing, "failed in S(link)"),
        (:other, Kind(1), "DomainError with 1:\nfailed in receive!"),
        (:other, Kind(2), "ArgumentError: failed in step!"),
    ]
        link = connect(Service(Failing{Where}, Tuple{Kind}, Tuple{Pong}))
        isnothing(msg) || send(link, msg)
        msgs, failure = received(link)
        expected = Where === :construct || msg.where == 1 ? Pong.(1:2) : Pong.(1:3)
        @test msgs == expected
        @test failure == ServiceFailed(text)
        @test sprint(showerror, failure) == "ServiceFailed: $text"
        # every later call throws it again, without messages; sending still never fails
        @test send(link, Kind(1)) === nothing
        @test_throws ServiceFailed(text) foreach_received(m -> error("no message expected"), link)
        @test_throws ServiceFailed(text) foreach_received(m -> error("no message expected"), link)
    end
end

@testitem "native service: two connects are independent" setup = [Services] begin
    using .Services: ECHO, Ping, Pong, received
    a, b = connect(ECHO), connect(ECHO)
    foreach(i -> send(a, Ping(i)), 1:5)
    foreach(i -> send(b, Ping(-i)), 1:3)
    @test received(a; n = 5) == (Pong.(1:5), nothing)
    @test received(b; n = 3) == (Pong.(-(1:3)), nothing)
    sleep(0.1)
    @test foreach_received(m -> error("no message expected"), a) === nothing
    @test foreach_received(m -> error("no message expected"), b) === nothing
end

@testitem "service_name: of the whole type, a file name" begin
    using Isolates: service_name
    name(S) = service_name(Service(S, Tuple{}, Tuple{}))
    for (S, expected) in [
        Some{Int8} => "Base.Some_7BCore.Int8_7D",
        Some => "Base.Some",
        Val{:a} => "Base.Val_7B_3Aa_7D",
        Val{3} => "Base.Val_7B3_7D",
        Val{Int8(3)} => "Base.Val_7BCore.Int8_283_29_7D",
        Val{Union{Nothing,Int8}} => "Base.Val_7BUnion_7BCore.Nothing_2CCore.Int8_7D_7D",
        Val{Tuple{}} => "Base.Val_7BCore.Tuple_7B_7D_7D",
        Val{Vector} => "Base.Val_7BCore.Array_7BT_2C1_7D_20where_20T_7D",
    ]
        @test name(S) == expected
        @test occursin(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*$", name(S))
    end
    @test (@inferred service_name(Service(Some{Int8}, Tuple{}, Tuple{}))) == "Base.Some_7BCore.Int8_7D"
    long = Val{ntuple(identity, 100)}
    @test_throws ArgumentError name(long)
end
