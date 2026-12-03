# In a page's module: `connect` starts a Web Worker (`IsolatesWasmPagesExt.web_connect`).
Isolates.connect(service::Isolates.Service{S, In, Out}) where {S, In, Out} = IsolatesWasmPagesExt.web_connect(service)
