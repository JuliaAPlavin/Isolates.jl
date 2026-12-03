# Isolates.jl

A computation isolated from its user, reached only by typed messages: natively a task fed by channels, in the browser
(with WasmPages) a Web Worker fed by encoded messages.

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

Natively the computation runs on a thread of Julia's default pool (`julia -t auto`).

## In the browser (with WasmPages)

```julia
using WasmPages, Isolates
WasmPages.build("dist", WasmModule("main", Isolates.web_page_part(), app_parts...),
                Isolates.web_worker(SQUARER, worker_parts...); title = "My app")
```

The worker is compiled statically: `S(link)` must infer concretely, so store the link with a concrete type (as
`Squarer{L}` above). Needs a browser with JavaScript Promise Integration.

## Wire format: `encode(x)`, `decode(T, bytes)`

The type is the schema: the bytes hold values only, no type tags or field names. Little-endian throughout.

| Declared type | Bytes |
|---|---|
| `Int8` … `Int128`, `UInt8` … `UInt128`, `Float16/32/64` | the value, `sizeof` bytes |
| `Bool` | one byte, 0 or 1 |
| `Char` | its `UInt32` bits (any `Char`, valid or not, round-trips) |
| enum (`@enum`) | its base integer |
| `String` | `Int64` count of code units, then the bytes as they are |
| `Array{T,N}` | `N` `Int64` sizes, then the elements in column-major order, each as declared `T` |
| immutable struct, `Tuple`, `NamedTuple` | its fields in order, each as its declared type |
| `Union{Nothing,T}`, `T` concrete | `Bool`, then the `T` if true |
| `StructArray` (with StructArrays loaded) | its components (a `NamedTuple` or `Tuple` of arrays) |

```julia
encode(Int32(1)) == [0x01, 0x00, 0x00, 0x00]
encode("ab") == [0x02, 0, 0, 0, 0, 0, 0, 0, 0x61, 0x62]
encode((Int8(1), nothing, (a = true,))) == [0x01, 0x01]
```

### Frames (browser transport)

A message travels as `encode((Int32(k), msg))`, `k` the 1-based position of its type in the service's `In` or `Out`.
Kind 0 is the computation's failure, `encode((Int32(0), text))`, the worker's last frame.

## Tests

```sh
julia --project=test test/runtests.jl   # the browser tests need headless Chromium
```
