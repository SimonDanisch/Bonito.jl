# The BonitoAgents dial-back bridge uses data (D) for Bonito frames and
# control (C) for mount requests and asset registrations.
const PROXY_DATA = UInt8('D')
const PROXY_CONTROL = UInt8('C')

struct ProxySocket
    websocket::HTTP.WebSockets.WebSocket
    lock::ReentrantLock
end
ProxySocket(ws::HTTP.WebSockets.WebSocket) = ProxySocket(ws, ReentrantLock())

function proxy_frame(tag::UInt8, payload::AbstractVector{UInt8})
    bytes = Vector{UInt8}(undef, length(payload) + 1)
    bytes[1] = tag
    copyto!(bytes, 2, payload, firstindex(payload), length(payload))
    return bytes
end

function Base.write(socket::ProxySocket, data::Vector{UInt8})
    lock(socket.lock) do
        try
            HTTP.WebSockets.send(socket.websocket, data)
        catch error
            disconnected_proxy_socket(error) || rethrow()
        end
    end
    return nothing
end

disconnected_proxy_socket(error) =
    error isa HTTP.WebSockets.WebSocketError && error.message.code in (1000, 1001, 1005, 1006)

proxy_control(data) = proxy_frame(PROXY_CONTROL, MsgPack.pack(data))
proxy_send(socket::ProxySocket, bytes) = write(socket, proxy_frame(PROXY_DATA, bytes))
proxy_asset_add(socket::ProxySocket, key, mime, total, cached) =
    write(socket, proxy_control(Dict("op" => "asset_add", "key" => key, "mime" => mime,
                                     "total" => total, "cached" => cached)))
proxy_asset_remove(socket::ProxySocket, key) =
    write(socket, proxy_control(Dict("op" => "asset_remove", "key" => key)))

struct WorkerProxy
    session::Session{ProxyConnection{ProxySocket}}
    apps::Dict{String,App}
end

"""Register an app for a single mount through the worker's proxy."""
function register_app!(proxy::WorkerProxy, id::AbstractString, app::App)
    lock(deletion_lock(proxy.session)) do
        proxy.apps[id] = app
    end
    return id
end

function delegate_proxy_app(proxy::WorkerProxy, id, sub_id)
    # A returned result is mounted once. Once rendered, the subsession
    # owns its state and the registration can be discarded.
    session, app = lock(deletion_lock(proxy.session)) do
        app = proxy.apps[id]
        sub = Session(proxy.session; id=sub_id)
        sub.current_app[] = app
        delete!(proxy.apps, id)
        return sub, app
    end
    try
        dom = session_dom(session, app; init=false)
        err = session.init_error[]
        isnothing(err) || throw(err)
        html = sprint(show, dom)
        init_url = url(session, BinaryAsset(session, get_messages!(session)))
        return [session.id, html, init_url]
    catch
        close(session)
        rethrow()
    end
end

function export_proxy_app(proxy::WorkerProxy, id, sub_id)
    app = lock(deletion_lock(proxy.session)) do
        pending = get(proxy.apps, id, nothing)
        pending === nothing || return pending
        sub = get_session(proxy.session, sub_id)
        sub === nothing && error("The remote app has closed")
        return sub.current_app[]::App
    end
    # Export in its own session so the live mount keeps its assets and messages.
    copy = App(app.handler; title=app.title, favicon=app.favicon)
    session = Session(NoConnection(); asset_server=NoServer(), compression_enabled=false)
    try
        io = IOBuffer()
        export_static(io, copy; session)
        failure = session.init_error[]
        failure === nothing || throw(failure)
        return String(take!(io))
    finally
        close(session)
    end
end

function worker_proxy_control(proxy::WorkerProxy, data)
    parent = proxy.session
    request = get(data, "id", nothing)
    op = data["op"]
    try
        result = if op == "delegate"
            delegate_proxy_app(proxy, data["app"], data["sub"])
        elseif op == "export_html"
            export_proxy_app(proxy, data["app"], data["sub"])
        elseif op == "asset_read"
            read_proxy_asset(parent.asset_server.registry, data["key"], data["start"], data["stop"])
        elseif op == "close"
            if haskey(data, "app")
                lock(deletion_lock(parent)) do
                    pop!(proxy.apps, data["app"], nothing)
                end
            else
                session = get_session(parent, data["sub"])
                isnothing(session) || close(session)
            end
        else
            error("Unknown proxy operation $(repr(op))")
        end
        if request !== nothing
            write(connection(parent).driver, proxy_control(Dict("op" => "reply", "id" => request, "val" => result)))
        end
    catch error
        if request !== nothing
            write(connection(parent).driver,
                  proxy_control(Dict("op" => "reply", "id" => request, "err" => sprint(showerror, error))))
        else
            @warn "Could not close the remote app" exception=(error, catch_backtrace())
        end
    end
    return nothing
end

"""
    serve_proxy(on_connect, address, prefix, compression)

Connect a worker to a host proxy. `on_connect` receives the worker's app
registry. The caller owns the worker process and runs this on a separate task.
"""
function serve_proxy(on_connect, address, prefix, compression)
    HTTP.WebSockets.open(address; maxframesize=typemax(Int) ÷ 4) do ws
        socket = ProxySocket(ws)
        session = Session(ProxyConnection(prefix, socket); id=prefix,
                          asset_server=ProxyAssetServer(socket), compression_enabled=compression)
        # Only the rendered children receive JSDoneLoading from the browser.
        put!(session.connection_ready, true)
        proxy = WorkerProxy(session, Dict{String,App}())
        ordered = Channel{AbstractDict}(Inf)
        handler = @async for message in ordered
            try
                process_message(session, message)
            catch error
                @warn "Could not process a proxied browser message" exception=(error, catch_backtrace())
            end
        end
        try
            on_connect(proxy)
            for frame in ws
                isempty(frame) && continue
                data = MsgPack.unpack(Vector{UInt8}(@view frame[2:end]))
                if frame[1] == PROXY_DATA
                    # A handler waiting for evaljs_value needs its reply even
                    # while the ordered browser-message task is suspended.
                    is_evaljs_reply(session, data) ? process_message(session, data) : put!(ordered, data)
                elseif frame[1] == PROXY_CONTROL
                    @async worker_proxy_control(proxy, data)
                end
            end
        finally
            close(ordered)
            close(connection(session))
            close(session)
            wait(handler)
        end
    end
    return nothing
end

mutable struct HostProxy
    session::Session
    server::Server
    address::String
    prefix::String
    compression::Bool
    assets::ChildAssetServer
    outbound::Channel{Vector{UInt8}}
    pending::Dict{Int,Channel{Any}}
    lock::ReentrantLock
    request::Threads.Atomic{Int}
    connected::Channel{Nothing}
    on_close::Union{Nothing,Observables.ObserverFunction}
end

function proxy_enqueue!(proxy::HostProxy, frame)
    lock(proxy.lock) do
        isopen(proxy.outbound) || return false
        put!(proxy.outbound, frame)
        return true
    end
end

proxy_forward(proxy::HostProxy, data) =
    (proxy_enqueue!(proxy, proxy_frame(PROXY_DATA, MsgPack.pack(data))); nothing)

function request_proxy(proxy::HostProxy, op; args...)
    id = Threads.atomic_add!(proxy.request, 1)
    reply = Channel{Any}(1)
    lock(proxy.lock) do
        isopen(proxy.outbound) || error("The worker disconnected")
        proxy.pending[id] = reply
    end
    try
        ctrl = Dict{String,Any}("op" => op, "id" => id, (string(k) => v for (k, v) in args)...)
        proxy_enqueue!(proxy, proxy_control(ctrl)) || error("The worker disconnected")
        timedwait(() -> isready(reply), PROXY_FETCH_TIMEOUT) === :ok ||
            error("The worker timed out on proxy request $(repr(op))")
        result = take!(reply)
        result isa Exception && throw(result)
        return result
    finally
        lock(proxy.lock) do
            delete!(proxy.pending, id)
        end
    end
end

proxy_bytes(bytes::Vector{UInt8}) = bytes
proxy_bytes(bytes::MsgPack.Extension) = Vector{UInt8}(bytes.data)
proxy_bytes(::Nothing) = nothing
proxy_fetch(proxy::HostProxy, key, start, stop) =
    proxy_bytes(request_proxy(proxy, "asset_read"; key, start, stop))

function host_proxy_control(proxy::HostProxy, data)
    op = data["op"]
    lock(proxy.lock) do
        isopen(proxy.outbound) || return
        if op == "reply"
            reply = pop!(proxy.pending, Int(data["id"]), nothing)
            if reply !== nothing
                value = haskey(data, "err") ? ErrorException(data["err"]) : get(data, "val", nothing)
                put!(reply, value)
            end
        elseif op == "asset_add"
            asset = RemoteAsset(data["key"], data["mime"], Int(data["total"]), proxy_bytes(data["cached"]), proxy)
            register_proxy_asset!(proxy.assets, asset)
        elseif op == "asset_remove"
            release_proxy_asset!(proxy.assets, data["key"])
        end
    end
    return nothing
end

function disconnect_proxy!(proxy::HostProxy)
    lock(proxy.lock) do
        isopen(proxy.outbound) || return
        close(proxy.outbound)
        for reply in values(proxy.pending)
            put!(reply, ErrorException("The worker disconnected"))
        end
        empty!(proxy.pending)
    end
    unregister_remote!(proxy.session, proxy.prefix)
    close(proxy.assets)
    return nothing
end

function serve_host_proxy(proxy::HostProxy, ws)
    accepted = lock(proxy.lock) do
        isopen(proxy.outbound) && !isready(proxy.connected) || return false
        put!(proxy.connected, nothing)
        return true
    end
    accepted || return
    socket = ProxySocket(ws)
    @async try
        for frame in proxy.outbound
            write(socket, frame)
        end
    finally
        disconnect_proxy!(proxy)
        close(ws)
    end
    browser = Channel{Vector{UInt8}}(Inf)
    @async for bytes in browser
        isopen(proxy.session) && write(connection(proxy.session), bytes)
    end
    try
        for frame in ws
            isempty(frame) && continue
            bytes = Vector{UInt8}(@view frame[2:end])
            if frame[1] == PROXY_DATA
                put!(browser, bytes)
            elseif frame[1] == PROXY_CONTROL
                host_proxy_control(proxy, MsgPack.unpack(bytes))
            end
        end
    catch error
        # A stopped worker can disconnect without a WebSocket close frame.
        disconnected_proxy_socket(error) || rethrow()
    finally
        disconnect_proxy!(proxy)
        close(browser)
    end
    return nothing
end

"""
    listen_proxy(session)

Listen on a private loopback endpoint for a process that will render apps for
`session`. Pass the address, prefix, and compression to `serve_proxy`.
"""
function listen_proxy(session::Session)
    root = root_session(session)
    root.asset_server isa ChildAssetServer ||
        throw(ArgumentError("Remote app mounts require an HTTP asset server"))
    server = Server("127.0.0.1", 0)
    route = "/" * string(uuid4())
    prefix = string(uuid4())
    proxy = HostProxy(root, server, "ws://127.0.0.1:$(server.port)$route", prefix,
        compression_enabled(root), similar(root.asset_server), Channel{Vector{UInt8}}(Inf),
        Dict{Int,Channel{Any}}(), ReentrantLock(), Threads.Atomic{Int}(0), Channel{Nothing}(1), nothing)
    HTTPServer.websocket_route!(server, route => ((_, ws) -> serve_host_proxy(proxy, ws)))
    register_remote!(root, RemoteSession(prefix, proxy))
    proxy.on_close = on(root.on_close) do _
        @async close(proxy)
    end
    return proxy
end

function Base.close(proxy::HostProxy)
    disconnect_proxy!(proxy)
    proxy.on_close === nothing || off(proxy.on_close)
    close(proxy.server)
    return nothing
end

"""A worker-side app registration mounted in the session that renders it."""
struct RemoteAppRef
    proxy::HostProxy
    id::String
    sub_id::String
end

RemoteAppRef(proxy::HostProxy, id::AbstractString) =
    RemoteAppRef(proxy, String(id), proxy.prefix * "/" * string(uuid4()))

release_remote_app!(ref::RemoteAppRef) =
    (proxy_enqueue!(ref.proxy, proxy_control(Dict("op" => "close", "app" => ref.id))); nothing)

jsrender(session::Session, ref::RemoteAppRef) = render_remote_app(session.asset_server, session, ref)

function render_remote_app(::AbstractAssetServer, session::Session, ref::RemoteAppRef)
    sub_id, html, init_url = request_proxy(ref.proxy, "delegate"; app=ref.id, sub=ref.sub_id)
    # Mount and dispose in the output subsession, independently of the worker.
    on(session, session.on_close) do _
        proxy_enqueue!(ref.proxy, proxy_control(Dict("op" => "close", "sub" => sub_id)))
    end
    on_document_load(session, js"""
        Bonito.init_session($(sub_id), Bonito.fetch_binary($(init_url)), "sub", $(ref.proxy.compression));
    """)
    return jsrender(session, DOM.div(Base.HTML{String}(html); dataBonitoRemote=sub_id))
end

function render_remote_app(::NoServer, session::Session, ref::RemoteAppRef)
    html = request_proxy(ref.proxy, "export_html"; app=ref.id, sub=ref.sub_id)
    frame = DOM.iframe(; srcdoc=html, title="Remote app output",
                       style="display:block;width:100%;border:0")
    on_document_load(session, js"""
        const frame = $(frame);
        let observer;
        function fit() {
            observer?.disconnect();
            const body = frame.contentDocument?.body;
            const content = body?.querySelector('[data-jscall-id="root"]') ?? body;
            if (!content) return;
            body.style.margin = "0";
            function resize() {
                const height = Math.ceil(content.getBoundingClientRect().height) + "px";
                if (frame.style.height !== height) frame.style.height = height;
            }
            observer = new ResizeObserver(() => requestAnimationFrame(resize));
            observer.observe(content);
            resize();
        }
        frame.addEventListener("load", fit);
        fit();
    """)
    return jsrender(session, frame)
end
