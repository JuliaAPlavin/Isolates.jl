# Isolates.jl

A computation isolated from its user, reached only by typed messages. Natively it runs on a task of its own, fed by
channels of the message values; in the browser (extension `IsolatesWasmPagesExt`, with WasmPages) it runs in a Web
Worker, fed by the messages encoded as bytes.

```julia
using Isolates
import Isolates: receive!, busy, step!

struct Square; x::Float64; end
struct Squared; x::Float64; y::Float64; end

struct Squarer{L}
    link::L   # a Link{Tuple{Squared}, Tuple{Square}}
    pending::Vector{Float64}
end
Squarer(link) = Squarer(link, Float64[])
receive!(s::Squarer, m::Square) = push!(s.pending, m.x)
busy(s::Squarer) = !isempty(s.pending)
step!(s::Squarer) = (x = popfirst!(s.pending); send(s.link, Squared(x, x^2)))

const SQUARER = Service(Squarer, Tuple{Square}, Tuple{Squared})

link = connect(SQUARER)        # a new, independent computation
send(link, Square(3.0))        # never waits
foreach_received(link) do m    # never waits: the messages arrived so far, each as its concrete type
    @show m
end
```

- `Service(S, In, Out)`: `In`, `Out` are `Tuple` types of the message types each way: concrete, distinct, encodable
  (checked, natively too). The app defines `S(link)`, `receive!(s, msg)` per type of `In`, `busy(s)::Bool` and
  `step!(s)`: a bounded part of the work, which may `send` any number of replies.
- The loop of a computation: if not `busy`, wait for a message; deliver every arrived message, in order, by
  `receive!`; if `busy`, `step!`; repeat.
- `send(link, msg)` never waits and never fails, also after the other end failed; order is kept, the queue unbounded.
  Natively the value itself is passed: do not mutate it after sending.
- An exception in `S(link)`, `receive!` or `step!` stops the computation. The user's `foreach_received` then delivers
  the messages sent before it, and throws `ServiceFailed` (its `message`: the exception's `showerror` text) on that
  call and every later one.
- Natively `connect` starts the computation with `Threads.@spawn` (`:default` pool); run Julia with `-t auto`.

## In the browser (with WasmPages)

```julia
using WasmPages, Isolates
WasmPages.build("dist", WasmModule("main", Isolates.web_page_part(), app_parts...),
                Isolates.web_worker(SQUARER, worker_parts...); title = "My app")
```

- `Isolates.web_page_part()`: in the page's module, `connect(service)` starts a Web Worker (WasmPages'
  `wasm_pages_worker.mjs`) that loads the module of the service, `Isolates.web_worker(service, parts...)`, named
  `Isolates.service_name(service)`.
- Messages travel encoded (frames below), copied once each way between Julia's and JavaScript's memory and transferred
  between the threads. The worker runs the same loop as natively (one
  export, `isolates_main`), suspended by WebAssembly JavaScript Promise Integration (JSPI) while it waits for a message
  and after each step until the worker's next task (a `MessageChannel` message to itself, which unlike nested
  `setTimeout(0)` is not clamped), so that the page's messages arrive between steps. Each turn of the loop is a call of
  its own (`Isolates.serve!`, `@noinline`): a WebAssembly engine runs a call in the code it had when called (no
  on-stack replacement), so the never-returning loop's work gets the engine's optimized code only in such calls.
- Workers need a browser with JSPI: Chrome 137, Firefox 153, Safari 27 or later. Elsewhere the worker fails to load
  its module, and `foreach_received` throws `ServiceFailed` saying so.
- Failures that end as `ServiceFailed`: a Julia exception in `S(link)`, `receive!` or `step!` (its `showerror` text,
  as natively where the Wasm module can compile that `showerror`); a trap or JavaScript error in the worker's module
  (`String(e)`, e.g. `RuntimeError: memory access out of bounds`); the module failing to load
  (`Could not load: Error: missing imports: ...`); the worker's error event (its message, else
  `Worker <name>: error event`).
- The computation's calls are compiled statically: `S(link)` must be inferred concrete, so store the link with a
  concrete type (a type parameter, as `Squarer{L}` with `link::L`); otherwise compiling the worker fails.
- `service_name(service)`: `S` written out fully qualified, with its parameters (`type_string`), every byte but ASCII
  letters, digits and `.` as `_` and two hex digits: `SynchrayWeb.RenderSession{SynchrayWeb.WebGPUDevice}` is
  `SynchrayWeb.RenderSession_7BSynchrayWeb.WebGPUDevice_7D`.

## Wire format: `encode(x)`, `decode(T, bytes)`

The type is the schema: the bytes hold values only, no type tags or field names. Little-endian throughout.

| Declared type | Bytes |
|---|---|
| `Int8` … `Int128`, `UInt8` … `UInt128`, `Float16/32/64` | the value, `sizeof` bytes |
| `Bool` | one byte, 0 or 1 |
| `Char` | its `UInt32` bits (`reinterpret(UInt32, c)`: UTF-8 bytes, first byte most significant), so any `Char`, valid or not, round-trips |
| enum (`@enum`) | its base integer |
| `String` | `Int64` count of code units, then the bytes as they are |
| `Array{T,N}` | `N` `Int64` sizes, then the elements in column-major order, each as declared `T` |
| immutable struct, `Tuple`, `NamedTuple` | its fields in order, each as its declared type; nothing for a field-less one (`nothing`, `()`) |
| `Union{Nothing,T}`, `T` concrete (a field, an element type, or `decode`'s type) | `Bool` then, if true, the `T` |
| `StructArray` (with StructArrays loaded) | its components (a `NamedTuple` or `Tuple` of arrays) |

```julia
encode(Int32(1)) == [0x01, 0x00, 0x00, 0x00]
encode("ab") == [0x02, 0, 0, 0, 0, 0, 0, 0, 0x61, 0x62]
encode((Int8(1), nothing, (a = true,))) == [0x01, 0x01]
```

Values are rebuilt field by field without calling constructors (a `StructArray` by its constructor, which checks that
its components agree in shape). Other types: mutable structs, abstract or non-`Nothing` union field types, pointers,
`Symbol`s, are an `ArgumentError` naming the offending type. `decode` throws `ArgumentError` on input that ends within
a value, leftover bytes, a `Bool` byte above 1, an enum value outside the enum, a negative size, or sizes whose
elements cannot fit in the rest of the input.

Encoders and decoders are generated per type, without runtime dispatch, so they compile with WasmCodegen; the tests
check that the Wasm module's bytes equal the native ones.

### Frames (browser transport)

A message `msg` of one of the types of `Ts` (the service's `In` from page to worker, `Out` from worker to page) travels
as `encode((Int32(k), msg))`, `k` the 1-based position of `typeof(msg)` in `Ts`. Kind 0 is the computation's failure,
`encode((Int32(0), text))`, the last frame from a worker: the page keeps it, and `foreach_received` throws
`ServiceFailed(text)` on it, on every call.
