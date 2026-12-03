module IsolatesWasmPagesExt

import Isolates: send, foreach_received, web_page_part, web_worker, wait_message, between_steps, stop
using Isolates: Isolates, Service, Link, ServiceFailed, run_service, service_name, encode_frame, decode_frame
using WasmPages: Part, JSPart, WasmModule
using WasmPages.WasmCodegen: Entry

# the imports of module "isolates", C ABI: `isolates_page.mjs` gives the page's, `isolates_service.mjs` the worker's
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

function foreach_received(f::F, ::Link{<:Tuple, Receive, WorkerPort}) where {F, Receive}
    while true
        n = ccall((:next, IMPORTS), Int64, ())
        n < 0 && return nothing
        bytes = Vector{UInt8}(undef, n)
        ccall((:take, IMPORTS), Cvoid, (Ptr{UInt8}, Csize_t), bytes, n)
        decode_frame(f, Receive, bytes)
    end
end

# suspending imports: until a message arrived; until the worker's other tasks (the page's messages) ran
wait_message(::Link{<:Tuple, <:Tuple, WorkerPort}) = ccall((:wait, IMPORTS), Cvoid, ())
between_steps(::Link{<:Tuple, <:Tuple, WorkerPort}) = ccall((:pause, IMPORTS), Cvoid, ())
stop(::Link{<:Tuple, <:Tuple, WorkerPort}, text::String) =
    ccall((:fail, IMPORTS), Cvoid, (Ptr{UInt8}, Csize_t), text, ncodeunits(text))

"`isolates_main(service)` (entry): the computation's loop; returns only after the computation failed."
isolates_main(::Service{S, In, Out}) where {S, In, Out} = run_service(S, Link{Out, In}(WorkerPort()))

const SERVICE_JS = joinpath(@__DIR__, "isolates_service.mjs")

web_worker(service::Service, parts::Part...) =
    WasmModule(service_name(service),
               Part(entries = [Entry(isolates_main, (typeof(service),))],
                    js = [JSPart(file = SERVICE_JS, import_libraries = [IMPORTS], suspending = true)]),
               parts...)

end
