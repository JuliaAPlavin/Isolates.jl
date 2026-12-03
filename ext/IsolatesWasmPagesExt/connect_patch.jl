# In a page's module: `connect` starts a Web Worker running the service's module.
function Isolates.connect(service::Isolates.Service{S, In, Out}) where {S, In, Out}
    name = Isolates.service_name(service)
    id = ccall((:connect, IsolatesWasmPagesExt.IMPORTS), Int32, (Ptr{UInt8}, Csize_t), name, ncodeunits(name))
    Isolates.Link{In, Out}(IsolatesWasmPagesExt.PagePort(id))
end
