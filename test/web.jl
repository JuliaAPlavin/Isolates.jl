@testmodule Web begin
    using Isolates
    import Isolates: receive!, busy, step!
    using WasmPages: WasmPages, WasmModule, Part, JSPart
    using WasmPages.WasmCodegen: Entry
    import JSON, NodeJS_24_jll

    const PagePort = Base.get_extension(Isolates, :IsolatesWasmPagesExt).PagePort

    ## services (natively too)

    struct Ping
        i::Int64
    end
    struct Pong
        i::Int64
    end
    struct Step
        n::Int64
        received::Vector{Int64}   # the Pings received since the step before
    end
    struct Data
        v::Vector{Float64}
    end
    struct Start
        steps::Int64
    end

    "Replies to each Ping with a Pong, up to 7 per step."
    mutable struct Echo{L}
        const link::L
        const pending::Vector{Int64}
    end
    Echo(link) = Echo(link, Int64[])
    receive!(s::Echo, m::Ping) = push!(s.pending, m.i)
    busy(s::Echo) = !isempty(s.pending)
    step!(s::Echo) = foreach(_ -> send(s.link, Pong(popfirst!(s.pending))), 1:min(7, length(s.pending)))
    const ECHO = Service(Echo, Tuple{Ping}, Tuple{Pong})

    "Runs the steps its Start messages ask for, each some work, then `Step` (the Pings received since the step
    before) and three Pongs."
    mutable struct Runner{L}
        const link::L
        steps::Int64
        done::Int64
        work::Float64
        const received::Vector{Int64}
    end
    Runner(link) = Runner(link, 0, 0, 0.0, Int64[])
    receive!(s::Runner, m::Start) = (s.steps += m.steps)
    receive!(s::Runner, m::Ping) = push!(s.received, m.i)
    busy(s::Runner) = s.done < s.steps
    function step!(s::Runner)
        s.work += sum(sin, 1:20000)
        s.done += 1
        send(s.link, Step(s.done, copy(s.received)))
        empty!(s.received)
        foreach(i -> send(s.link, Pong(10s.done + i)), 1:3)
    end
    const RUNNER = Service(Runner, Tuple{Start, Ping}, Tuple{Step, Pong})

    "Doubles the data it gets."
    mutable struct Doubler{L}
        const link::L
        const pending::Vector{Data}
    end
    Doubler(link) = Doubler(link, Data[])
    receive!(s::Doubler, m::Data) = push!(s.pending, m)
    busy(s::Doubler) = !isempty(s.pending)
    step!(s::Doubler) = send(s.link, Data(2 .* popfirst!(s.pending).v))
    const DOUBLER = Service(Doubler, Tuple{Data}, Tuple{Data})

    "Replies `Pong(1)`, `Pong(2)`, then fails: in `S(link)` if `Where` is `:construct`, else as its `Kind` message
    says: 1 in `receive!`, 2 in `step!` (after `Pong(3)`), 3 by a trap in `step!` (after `Pong(3)`; browser only)."
    struct Kind
        where::Int8
    end
    "An exception of the app's own, with its own `showerror`."
    struct KindFailed <: Exception
        kind::Int8
    end
    Base.showerror(io::IO, e::KindFailed) = print(io, "KindFailed: failed in receive! of kind ", e.kind)
    mutable struct Failing{Where, L}
        const link::L
        kind::Int8
    end
    function Failing{Where}(link::L) where {Where, L}
        send(link, Pong(1))
        send(link, Pong(2))
        Where === :construct && error("failed in S(link)")
        Failing{Where, L}(link, 0)
    end
    function receive!(s::Failing, m::Kind)
        m.where == 1 && throw(KindFailed(m.where))
        s.kind = m.where
    end
    busy(s::Failing) = s.kind != 0
    function step!(s::Failing)
        send(s.link, Pong(3))
        if s.kind == 3
            s.kind = unsafe_load(Ptr{Int8}(UInt(s.kind) << 61))   # beyond the memory: a trap
            return
        end
        throw(ArgumentError("failed in step!"))
    end
    const FAILING_CONSTRUCT = Service(Failing{:construct}, Tuple{Kind}, Tuple{Pong})
    const FAILING = Service(Failing{:other}, Tuple{Kind}, Tuple{Pong})

    "Its worker's module imports a function nobody gives: it fails to load."
    struct Unloadable{L}
        link::L
    end
    Unloadable(link::L) where {L} = (ccall((:absent, "isolates_test_absent"), Cvoid, ()); Unloadable{L}(link))
    const UNLOADABLE = Service(Unloadable, Tuple{Ping}, Tuple{Pong})

    ## the page's entries: links by the ids of their PagePorts

    const ECHO_LINKS = Link{Tuple{Ping}, Tuple{Pong}, PagePort}[]
    const RUNNER_LINKS = Link{Tuple{Start, Ping}, Tuple{Step, Pong}, PagePort}[]
    const DOUBLER_LINKS = Link{Tuple{Data}, Tuple{Data}, PagePort}[]
    const FAILING_LINKS = Link{Tuple{Kind}, Tuple{Pong}, PagePort}[]
    const UNLOADABLE_LINKS = Link{Tuple{Ping}, Tuple{Pong}, PagePort}[]

    got(id::Int32, kind::Integer, value::Integer) =
        ccall((:got, "isolates_test"), Cvoid, (Int32, Int32, Int64), id, Int32(kind), Int64(value))
    report(id, m::Pong) = got(id, 1, m.i)
    report(id, m::Step) = (got(id, 2, m.n); foreach(i -> got(id, 3, i), m.received))
    report(id, m::Data) = (got(id, 4, length(m.v)); got(id, 5, round(Int64, sum(m.v))))

    connect_to!(links, service) = (link = connect(service); push!(links, link); link.transport.id)
    link_of(links, id::Int32) = links[findfirst(l -> l.transport.id == id, links)]
    "Report what link `id` received; 1 after its failure (reported), else 0."
    function poll(links, id::Int32)
        try
            foreach_received(m -> report(id, m), link_of(links, id))
            Int32(0)
        catch e
            e isa ServiceFailed || rethrow()
            ccall((:failed, "isolates_test"), Cvoid, (Int32, Ptr{UInt8}, Csize_t), id, e.message, ncodeunits(e.message))
            Int32(1)
        end
    end

    echo_connect() = connect_to!(ECHO_LINKS, ECHO)
    echo_send(id::Int32, from::Int64, to::Int64) = foreach(i -> send(link_of(ECHO_LINKS, id), Ping(i)), from:to)
    echo_poll(id::Int32) = poll(ECHO_LINKS, id)
    runner_connect() = connect_to!(RUNNER_LINKS, RUNNER)
    runner_start(id::Int32, steps::Int64) = send(link_of(RUNNER_LINKS, id), Start(steps))
    runner_ping(id::Int32, i::Int64) = send(link_of(RUNNER_LINKS, id), Ping(i))
    runner_poll(id::Int32) = poll(RUNNER_LINKS, id)
    doubler_connect() = connect_to!(DOUBLER_LINKS, DOUBLER)
    doubler_send(id::Int32, n::Int64) = send(link_of(DOUBLER_LINKS, id), Data(collect(1.0:n)))
    doubler_poll(id::Int32) = poll(DOUBLER_LINKS, id)
    failing_construct_connect() = connect_to!(FAILING_LINKS, FAILING_CONSTRUCT)
    failing_connect() = connect_to!(FAILING_LINKS, FAILING)
    failing_kind(id::Int32, kind::Int32) = send(link_of(FAILING_LINKS, id), Kind(kind))
    failing_poll(id::Int32) = poll(FAILING_LINKS, id)
    unloadable_connect() = connect_to!(UNLOADABLE_LINKS, UNLOADABLE)
    unloadable_poll(id::Int32) = poll(UNLOADABLE_LINKS, id)

    const ENTRIES = [Entry(f, argtypes) for (f, argtypes) in [
        (echo_connect, ()), (echo_send, (Int32, Int64, Int64)), (echo_poll, (Int32,)),
        (runner_connect, ()), (runner_start, (Int32, Int64)), (runner_ping, (Int32, Int64)), (runner_poll, (Int32,)),
        (doubler_connect, ()), (doubler_send, (Int32, Int64)), (doubler_poll, (Int32,)),
        (failing_construct_connect, ()), (failing_connect, ()), (failing_kind, (Int32, Int32)), (failing_poll, (Int32,)),
        (unloadable_connect, ()), (unloadable_poll, (Int32,)),
    ]]

    "Natively: what `link` received until its service failed, and the failure."
    function received_until_failure(link; timeout = 60)
        msgs = Any[]
        t0 = time()
        while time() - t0 < timeout
            try
                foreach_received(m -> push!(msgs, m), link)
            catch e
                e isa ServiceFailed || rethrow()
                return msgs, e
            end
            sleep(0.001)
        end
        error("timed out")
    end

    "Build the test page into `out`."
    build(out) = WasmPages.build(out,
        WasmModule("main", Isolates.web_page_part(),
                   Part(entries = ENTRIES, js = [JSPart(file = joinpath(@__DIR__, "web", "driver.mjs"),
                                                        import_libraries = ["isolates_test"])])),
        Isolates.web_worker(ECHO), Isolates.web_worker(RUNNER), Isolates.web_worker(DOUBLER),
        Isolates.web_worker(FAILING_CONSTRUCT), Isolates.web_worker(FAILING),
        Isolates.web_worker(UNLOADABLE, Part(config = (; import_libraries = ["isolates_test_absent"])));
        title = "Isolates test")

    "Run the scenarios (name => JavaScript, which may `await`) in the page built in `root`, in headless Chromium."
    function in_page(root, scenarios)
        file = joinpath(mktempdir(), "scenarios.json")
        write(file, JSON.json(scenarios))
        JSON.parse(read(`$(NodeJS_24_jll.node()) $(joinpath(@__DIR__, "web", "scenarios.mjs")) $(WasmPages.BROWSER_HARNESS) $root $file`,
                        String))
    end
end

@testitem "web_worker: the module of a service's worker" setup = [Web] begin
    import WasmPages
    using WasmPages: WasmModule
    m = Isolates.web_worker(Web.ECHO)
    @test m.name == Isolates.service_name(Web.ECHO)
    p = only(m.parts)
    @test [e.name for e in p.entries] == ["isolates_main"]
    @test basename.(getfield.(p.js, :file)) == ["isolates_service.mjs", "isolates_frames.mjs"]
    @test first(p.js).suspending
    # the page's part, given twice (e.g. by two packages): once
    m = WasmPages.merge_parts(WasmModule("main", Isolates.web_page_part(), Isolates.web_page_part()))
    @test basename.(getfield.(m.js, :file)) == ["isolates_page.mjs", "isolates_frames.mjs"]
    @test length(m.config.extra_patches) == 1
    # a service name too long for the module's files
    @test_throws ArgumentError Isolates.web_worker(Service(Val{ntuple(identity, 100)}, Tuple{}, Tuple{}))
end

@testitem "web_worker: each turn of the loop a function of its own, which the loop calls" setup = [Web] begin
    import WasmPages
    using WasmPages: Part
    using WasmCodegen: WasmCodegen, Config
    # (function names kept: wasm-opt -g)
    m = WasmPages.merge_parts(Isolates.web_worker(Web.RUNNER, Part(config = (; optimize = `-O3 -g`))))
    c = WasmCodegen.compile(m.entries; config = Config(; m.config...))
    text = mktemp() do path, io
        write(io, c.bytes)
        close(io)
        read(`$(WasmCodegen.Binaryen_jll.wasmdis()) $path`, String)
    end
    @test occursin(r"\(func \$serve!_\d+ ", text)
    @test occursin(r"\(call \$serve!_\d+\n", text)
end

@testitem "browser: services in Web Workers of a page in headless Chromium" setup = [Web] begin
    using .Web: in_page, Pong, Kind, FAILING, FAILING_CONSTRUCT
    out = Web.build(mktempdir())
    # the page without the worker script: the workers' error event
    noworker = cp(out, mktempdir(); force = true)
    rm(joinpath(noworker, "wasm_pages_worker.mjs"))

    js = (; x = "const x = wasmPages.modules.main.exports, P = wasmPages;",
            n = "(id) => P.got[id]?.length ?? 0")
    r = in_page(out, Dict(
        # sent right after connect, before the worker loaded its module
        "order" => """$(js.x) const id = x.echo_connect(); x.echo_send(id, 1n, 1000n);
            const failed = await P.until(x.echo_poll, id, () => ($(js.n))(id) >= 1000);
            return { failed, got: P.got[id] };""",
        "independent" => """$(js.x) const a = x.echo_connect(), b = x.echo_connect();
            x.echo_send(a, 1n, 5n); x.echo_send(b, -3n, -1n); x.echo_send(a, 6n, 6n);
            await P.until(x.echo_poll, a, () => ($(js.n))(a) >= 6); await P.until(x.echo_poll, b, () => ($(js.n))(b) >= 3);
            await new Promise((r) => setTimeout(r, 100)); x.echo_poll(a); x.echo_poll(b);
            return { a: P.got[a], b: P.got[b] };""",
        "throughput" => """$(js.x) const id = x.echo_connect(); x.echo_send(id, 0n, 0n);
            await P.until(x.echo_poll, id, () => ($(js.n))(id) >= 1);
            const t0 = performance.now(); x.echo_send(id, 1n, 10000n);
            await P.until(x.echo_poll, id, () => ($(js.n))(id) >= 10001);
            return { ms: performance.now() - t0, inorder: P.got[id].every(([k, v], i) => k === 1 && v === i) };""",
        # Pings sent while the runner is busy reach receive! between its steps
        "busy" => """$(js.x) const id = x.runner_connect(), steps = 5000;
            const stepsGot = () => P.got[id]?.filter(([k]) => k === 2).length ?? 0;
            const pinged = (i) => P.got[id]?.some(([k, v]) => k === 3 && v === i);
            const pongs = () => P.got[id]?.filter(([k]) => k === 1).length ?? 0;
            x.runner_start(id, BigInt(steps));
            await P.until(x.runner_poll, id, () => stepsGot() >= 1);
            x.runner_ping(id, 1n);
            await P.until(x.runner_poll, id, () => pinged(1));
            x.runner_ping(id, 2n); x.runner_ping(id, 3n);
            await P.until(x.runner_poll, id, () => pinged(3));
            // the last step's three Pongs come after its Step: until those
            await P.until(x.runner_poll, id, () => pongs() >= 3 * steps);
            return { steps, got: P.got[id] };""",
        "big" => """$(js.x) const id = x.doubler_connect(), n = 1000000; x.doubler_send(id, 10n);
            await P.until(x.doubler_poll, id, () => ($(js.n))(id) >= 2);
            const t0 = performance.now(); x.doubler_send(id, BigInt(n));
            await P.until(x.doubler_poll, id, () => ($(js.n))(id) >= 4);
            return { ms: performance.now() - t0, got: P.got[id] };""",
        "failures" => """$(js.x) const out = {};
            for (const [name, connect, kind] of [['construct', x.failing_construct_connect, 0], ['receive', x.failing_connect, 1],
                                                 ['step', x.failing_connect, 2], ['trap', x.failing_connect, 3],
                                                 ['load', x.unloadable_connect, 0]]) {
              const id = connect(), poll = name === 'load' ? x.unloadable_poll : x.failing_poll;
              if (kind) x.failing_kind(id, kind);
              await P.until(poll, id, () => false);
              const got = P.got[id] ?? [], text = P.failed[id];
              // again: the same failure, no messages; sending still never fails
              if (kind) x.failing_kind(id, kind);
              P.failed[id] = null;
              const again = poll(id);
              out[name] = { got, text, again, textAgain: P.failed[id], gotAgain: P.got[id] ?? [] };
            }
            return out;""",
    ))
    @test (r.ready, r.error) == (true, nothing)
    rs = r.results
    @test rs.order == Dict("failed" => 0, "got" => [[1, i] for i in 1:1000])
    @test rs.independent == Dict("a" => [[1, i] for i in 1:6], "b" => [[1, i] for i in -3:-1])
    @test rs.throughput.inorder
    @info "10⁴ Ping/Pong round trips in Chromium" ms = rs.throughput.ms

    # every step, then its three Pongs; every Ping once, in order, received between two steps (the runner busy)
    got = rs.busy.got
    steps = [(i, v) for (i, (k, v)) in enumerate(got) if k == 2]
    @test last.(steps) == 1:rs.busy.steps
    @test all(steps) do (i, n)
        j = findnext(g -> g[1] != 3, got, i + 1)   # after the Pings the step reports
        got[j:j+2] == [[1, 10n + k] for k in 1:3]
    end
    pings = [(v, got[findlast(g -> g[1] == 2, got[1:i])][2]) for (i, (k, v)) in enumerate(got) if k == 3]
    @test first.(pings) == 1:3
    @test all(((_, n),) -> 1 < n < rs.busy.steps, pings)
    @test count(g -> g[1] == 1, got) == 3rs.busy.steps

    # 10⁶ Float64 there and back, doubled
    @test rs.big.got == [[4, 10], [5, 110], [4, 10^6], [5, 10^12 + 10^6]]
    @info "10⁶ Float64 there and back in Chromium" ms = rs.big.ms

    # failures: after the messages sent before; then again, without messages
    f = rs.failures
    pongs(n) = [[1, i] for i in 1:n]
    texts = Dict("construct" => "failed in S(link)", "receive" => "KindFailed: failed in receive! of kind 1",
                 "step" => "ArgumentError: failed in step!", "trap" => "RuntimeError: memory access out of bounds",
                 "load" => "Could not load: Error: missing imports: isolates_test_absent.absent")
    for (name, n) in ["construct" => 2, "receive" => 2, "step" => 3, "trap" => 3, "load" => 0]
        @test f[name].got == pongs(n)
        @test f[name].text == texts[name]
        @test (f[name].again, f[name].textAgain, f[name].gotAgain) == (1, texts[name], pongs(n))
    end
    # the same text as natively (a trap and a load failure have no native counterpart)
    for (name, service, msg) in [("construct", FAILING_CONSTRUCT, nothing), ("receive", FAILING, Kind(1)),
                                 ("step", FAILING, Kind(2))]
        link = connect(service)
        isnothing(msg) || send(link, msg)
        native = Web.received_until_failure(link)
        @test native == (Pong.(1:length(f[name].got)), ServiceFailed(f[name].text))
    end

    r = in_page(noworker, Dict("noworker" => """$(js.x) const id = x.echo_connect(); x.echo_send(id, 1n, 3n);
        await P.until(x.echo_poll, id, () => false); return { got: P.got[id] ?? [], text: P.failed[id] };"""))
    @test r.results.noworker == Dict("got" => [], "text" => "Worker $(Isolates.service_name(Web.ECHO)): error event")
    @test isempty(filter(l -> occursin("[exception]", l), r.logs))
end
