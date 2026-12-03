module IsolatesWasmPagesExt

import Isolates: send, foreach_received, web_page_part, web_worker
using Isolates: Isolates, Service, Link, ServiceFailed, receive!, busy, step!, service_name, encode_frame, decode_frame
using WasmPages: Part, JSPart, WasmModule
using WasmPages.WasmCodegen: Entry

# the imports of module "isolates", C ABI: `isolates_page.mjs` gives the page's, `isolates_worker.mjs` the worker's
const IMPORTS = "isolates"

## the page: the user's end of a connection, to a Web Worker

"The page's end of the connection to the `id`-th Web Worker it started."
struct PagePort
    id::Int32
end

"`connect(service)` in the page (`connect_patch.jl`)."
function web_connect(service::Service{S, In, Out}) where {S, In, Out}
    name = service_name(service)
    Link{In, Out}(PagePort(ccall((:connect, IMPORTS), Int32, (Ptr{UInt8}, Csize_t), name, ncodeunits(name))))
end

function send(link::Link{Send, <:Tuple, PagePort}, msg) where {Send}
    frame = encode_frame(msg, Send)
    ccall((:send, IMPORTS), Cvoid, (Int32, Ptr{UInt8}, Csize_t), link.transport.id, frame, length(frame))
end

function foreach_received(f::F, link::Link{<:Tuple, Receive, PagePort}) where {F, Receive}
    id = link.transport.id
    failed = Ref(Int32(0))
    while true
        n = ccall((:next, IMPORTS), Int64, (Int32, Ptr{Int32}), id, failed)
        n < 0 && return nothing
        bytes = Vector{UInt8}(undef, n)
        ccall((:take, IMPORTS), Cvoid, (Int32, Ptr{UInt8}, Csize_t), id, bytes, n)
        failed[] == 1 && throw(ServiceFailed(String(bytes)))
        decode_frame(f, Receive, bytes)
    end
end

const PAGE_JS = joinpath(@__DIR__, "isolates_page.mjs")
const WORKER_JS = joinpath(@__DIR__, "isolates_worker.mjs")
const CONNECT_PATCH = joinpath(@__DIR__, "connect_patch.jl")

web_page_part() = Part(js = [JSPart(file = PAGE_JS, import_libraries = [IMPORTS])],
                       files = ["isolates_worker.mjs" => WORKER_JS],
                       config = (; extra_patches = [CONNECT_PATCH],
                                   patch_bindings = [:Isolates => Isolates, :IsolatesWasmPagesExt => @__MODULE__]))

## the worker: the computation's end

"The worker's end of its one connection, to the page."
struct WorkerPort end

function send(link::Link{Send, <:Tuple, WorkerPort}, msg) where {Send}
    frame = encode_frame(msg, Send)
    ccall((:post, IMPORTS), Cvoid, (Ptr{UInt8}, Csize_t), frame, length(frame))
end

fail(text::String) = ccall((:fail, IMPORTS), Cvoid, (Ptr{UInt8}, Csize_t), text, ncodeunits(text))

"""
The slot of each service's computation (`slot(service)`, defined by `web_worker`): a constant `Ref`, in the worker's
image as an object of its own, set by `isolates_start`.
"""
function slot end

"`isolates_start(service)` (entry): the computation `S(link)`, into its slot."
function isolates_start(service::Service{S, In, Out}) where {S, In, Out}
    try
        slot(service)[] = S(Link{Out, In}(WorkerPort()))
    catch e
        fail(sprint(showerror, e))
    end
    nothing
end

"""
`isolates_tick(service)` (entry): deliver every arrived message by `receive!`, then `step!` if busy; whether it is
still busy (`Int32`).
"""
function isolates_tick(service::Service{S, In, Out}) where {S, In, Out}
    try
        s = slot(service)[]
        while true
            n = ccall((:next, IMPORTS), Int64, ())
            n < 0 && break
            bytes = Vector{UInt8}(undef, n)
            ccall((:take, IMPORTS), Cvoid, (Ptr{UInt8}, Csize_t), bytes, n)
            decode_frame(m -> receive!(s, m), In, bytes)
        end
        busy(s) && step!(s)
        Int32(busy(s))
    catch e
        fail(sprint(showerror, e))
        Int32(0)
    end
end

# the slots defined, by service type
const SLOTS = IdDict{Type, Symbol}()

function web_worker(service::Service{S, In, Out}, parts::Part...) where {S, In, Out}
    T = Core.Compiler.return_type(S, Tuple{Link{Out, In, WorkerPort}})
    # (Union{}: it always throws)
    isconcretetype(T) || T === Union{} ||
        throw(ArgumentError(string("the computation ", S, "(link) is inferred as ", T, ", not a concrete type")))
    get!(SLOTS, typeof(service)) do
        name = Symbol(:slot_, length(SLOTS) + 1)
        @eval begin
            const $name = Ref{$T}()
            slot(::$(typeof(service))) = $name
        end
        name
    end
    WasmModule(service_name(service),
               Part(entries = [Entry(isolates_start, (typeof(service),)), Entry(isolates_tick, (typeof(service),))],
                    config = (; import_libraries = [IMPORTS])),
               parts...)
end

end
