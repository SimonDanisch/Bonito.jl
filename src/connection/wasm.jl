"""
    WasmHost
    WasmHost(transport::Module)

Transport between Julia compiled to WebAssembly and its browser page. Host
implementations provide `send(host, bytes)`, `messages(host)` for the incoming
channel, and `publish_asset(host, bytes, mime)` for browser URLs. A host that
supports direct DOM updates also provides `js_function(host, name)`.

`WasmHost(WhiskHost)` adapts Whisk's module API to this interface.
"""
abstract type WasmHost end

js_function(::WasmHost, ::String) = nothing

struct ModuleWasmHost <: WasmHost
    transport::Module
end

WasmHost(transport::Module) = ModuleWasmHost(transport)
Sockets.send(host::ModuleWasmHost, bytes::Vector{UInt8}) = host.transport.post(bytes)
messages(host::ModuleWasmHost) = host.transport.messages()
publish_asset(host::ModuleWasmHost, bytes::Vector{UInt8}, mime::String) =
    host.transport.object_url(bytes, mime)
js_function(host::ModuleWasmHost, name::String) = host.transport.JSFunction(name)

# No browser is attached when constructing a connection for an export or workload.
struct OfflineWasmHost{F} <: WasmHost
    inbox::Channel{Vector{UInt8}}
    js::F
end

WasmHost() = OfflineWasmHost(Channel{Vector{UInt8}}(0), nothing)
Sockets.send(::OfflineWasmHost, ::Vector{UInt8}) = nothing
messages(host::OfflineWasmHost) = host.inbox
publish_asset(::OfflineWasmHost, ::Vector{UInt8}, ::String) = "about:blank"
js_function(host::OfflineWasmHost, name::String) = host.js(name)
js_function(::OfflineWasmHost{Nothing}, ::String) = nothing

"""
Where the Julia of a page runs as WebAssembly, which decides how its sessions show the
page ([`WasmConnection`](@ref)):

- [`WebWorker`](@ref)`()`: in a Web Worker, so the page answers while Julia computes. A
  session speaks Bonito's protocol with Bonito's JavaScript in the page.
- [`MainThread`](@ref)`()`: on the page's own thread, which waits while Julia computes. A
  session builds the page's DOM itself ([`WasmDOM`](@ref)), with no JavaScript of
  Bonito's between the app and the page.
"""
abstract type WasmRunner end

"Julia runs in a Web Worker of the page ([`WasmRunner`](@ref))."
struct WebWorker <: WasmRunner end

"Julia runs on the page's own thread ([`WasmRunner`](@ref))."
struct MainThread <: WasmRunner end

"""
    WasmConnection(host = WasmHost(); runner = WebWorker(), export_options = (;))

The connection of a session of a Julia that runs in the browser as WebAssembly, in the
page the session shows ([`WasmHost`](@ref)), in a worker or on the page's own thread
(`runner`, see [`WasmRunner`](@ref)). There is no socket and no server: messages are
handed over by the host, and assets become URLs of the browser ([`WasmAssetServer`](@ref)).

It is the default connection where the preference `wasm` of Bonito is set
([`SERVES_WASM`](@ref)), which the build of a module sets for the packages it compiles.

The hosting page provides `window.whisk` with `post(bytes)`, `receive(bytes)` and
the array `early`. A worker sends the rendered page (`P`) and Bonito's binary
messages (`B`). On the page's thread the browser sends DOM events (`E`).
"""
mutable struct WasmConnection <: FrontendConnection
    const host::WasmHost
    const runner::WasmRunner
    open::Bool
    const dom::Union{Nothing,WasmDOM}
    const export_options::NamedTuple
end

function WasmConnection(host::WasmHost = WasmHost(); runner::WasmRunner = WebWorker(),
                        export_options::NamedTuple = (;))
    return WasmConnection(host, runner, true, dom_for(runner, host), export_options)
end

dom_for(::WebWorker, ::WasmHost) = nothing
function dom_for(::MainThread, host::WasmHost)
    apply = js_function(host, "apply")
    return isnothing(apply) ? nothing : WasmDOM(apply)
end

Base.isopen(connection::WasmConnection) = connection.open
Base.close(connection::WasmConnection) = (connection.open = false; nothing)

function Base.write(connection::WasmConnection, bytes::AbstractVector{UInt8})
    send(connection.host, UInt8[UInt8('B'); bytes])
    return length(bytes)
end

function setup_connection(session::Session{WasmConnection})
    return js"""
    (() => {
        const julia = window.whisk;
        julia.receive = (bytes) => Bonito.process_message(Bonito.decode_binary(bytes, $(session.compression_enabled)));
        // what arrived before this script ran
        julia.early.splice(0).forEach(julia.receive);
        // Bonito takes anything but `true` from the send function as a dead connection
        Bonito.on_connection_open((binary) => { julia.post(binary); return true; }, $(session.compression_enabled));
    })()
    """
end

"""
    WasmAssetServer(host = WasmHost())

The assets of a session whose frontend is the page that hosts this Julia. There is no
server to load them from, and a page cannot take megabytes of them inline, so each one
is handed to the host, which gives it a URL of the browser's.
"""
struct WasmAssetServer <: AbstractAssetServer
    host::WasmHost
    urls::Dict{String,String}       # of the assets published so far, by their key
end
WasmAssetServer(host::WasmHost = WasmHost()) = WasmAssetServer(host, Dict{String,String}())

# sessions and their sub-sessions share the published assets
Base.similar(assets::WasmAssetServer) = assets
setup_asset_server(::WasmAssetServer) = nothing

function url(assets::WasmAssetServer, asset::AbstractAsset)
    is_online(asset) && return online_path(asset)
    return get!(assets.urls, unique_file_key(asset)) do
        publish_asset(assets.host, proxy_asset_bytes(asset), proxy_asset_mime(asset))::String
    end
end

# A recording session exercises these widgets once the page is ready.
function record_states(session::Session{WasmConnection}, dom::Hyperscript.Node)
    widgets = get_metadata(session, :precompile_widgets)
    isnothing(widgets) || note_widgets!(widgets, dom)
    return jsrender(session, dom)
end

"The session of a page that hosts Julia, with `connection` to it (no compression: zlib is not part of a module's runtime)."
wasm_page_session(connection::WasmConnection) =
    Session(connection; asset_server = WasmAssetServer(connection.host), compression_enabled = false)

"""
    wasm_session(app::App, host = WasmHost()) -> Session

Render `app` for the page of `host`, Julia running in a worker, and hand it the page;
returns the app's session.
"""
wasm_session(app::App, host::WasmHost = WasmHost()) = wasm_session(app, WasmConnection(host))

function wasm_session(app::App, connection::WasmConnection)
    session = wasm_page_session(connection)
    session.title = app.title
    dom = rendered_dom(session, app)
    dom isa Hyperscript.Node || (dom = DOM.div(dom))
    page = IOBuffer()
    write(page, 'P')
    page_html(page, session, dom; favicon = app.favicon)
    send(connection.host, take!(page))
    return session
end

"""
    serve(app::App, host::WasmHost; runner = WebWorker())
    serve(loaded, app::App, host::WasmHost; runner = WebWorker())

Render `app` for the page of `host`, where Julia runs as `runner` says
([`WasmRunner`](@ref)), and pass the page's messages to the app's session: until the
host's messages end, which is when the page is closed.

`loaded(session)` is called, in a task of its own, when the page has loaded the app:
the place to start what the reader should find running. (`serve` is compiled once for
any `loaded`: what a precompile workload compiles is what a page with another `loaded`
runs.)
"""
serve(@nospecialize(loaded), app::App, host::WasmHost; runner::WasmRunner = WebWorker()) =
    serve(loaded, app, WasmConnection(host; runner), runner)

# In a worker: the page gets the app as HTML, then Bonito's messages.
function serve(@nospecialize(loaded), app::App, connection::WasmConnection, ::WebWorker)
    session = wasm_session(app, connection)
    Base.errormonitor(@async begin
        wait_for_ready(session) === :success && loaded(session)
    end)
    return relay(session, messages(connection.host))
end

# On the page's thread: the session builds the page's DOM itself, and the page's messages
# are its DOM events.
function serve(@nospecialize(loaded), app::App, connection::WasmConnection, ::MainThread)
    dom = connection.dom
    isnothing(dom) && throw(ArgumentError("the main-thread host must supply the `apply` JavaScript function"))
    session = wasm_page_session(connection)
    session.title = app.title
    session.status = OPEN
    collector = start!(dom.collector)
    try
        mount!(session, app)
        handled!(collector)
        session.on_open[] = true
        Base.errormonitor(@async loaded(session))
        for message in messages(connection.host)
            try
                listener, value = dom_event(message)
                event!(dom, listener, value)
            catch failure
                @warn "error while handling a DOM event" exception = (failure, catch_backtrace())
            end
        end
    finally
        close(collector)
        close(session)
    end
    return nothing
end

"""
Whether `data`, a message of the page, only says what a value in the page is: it updates
an observable that nothing of the app listens to. The answer to a question of Julia's
([`evaljs_value`](@ref)) is such a message.
"""
function is_answer(session::Session, data::AbstractDict)
    get(data, "msg_type", nothing) == UpdateObservable || return false
    root = root_session(session)
    entry = @lock deletion_lock(root) get(root.session_objects, data["id"], nothing)
    observable = entry isa CachedEntry ? entry.object : entry
    observable isa Observable || return false
    # (Bonito's own listener, which tells the page of a change made in Julia, is on every observable the page has)
    return all(((_, listener),) -> listener isa JSUpdateObservable, Observables.listeners(observable))
end

"""
    relay(session, inbox)

Process a worker page's protocol messages in order. Answers to Julia's requests
are dispatched immediately so a handler awaiting one can finish.
"""
function relay(session::Session{WasmConnection}, inbox::Channel{Vector{UInt8}})
    ordered = Channel{AbstractDict}(Inf)
    handling = @async for data in ordered
        try
            process_message(session, data)
        catch failure
            @warn "error while processing a message of the page" exception = (failure, catch_backtrace())
        end
    end
    try
        for message in inbox
            if isempty(message)
                @warn "empty message received from the page"
                continue
            end
            data = deserialize_binary(message, session.compression_enabled)
            if is_answer(session, data)
                process_message(session, data)
            else
                put!(ordered, data)
            end
        end
    finally
        close(ordered)
        wait(handling)
        close(session)
    end
    return nothing
end
serve(app::App, host::WasmHost; runner::WasmRunner = WebWorker()) = serve(Returns(nothing), app, host; runner)

"""
The listener and the target's value (`nothing` for none) of a DOM event the page sent:
`E`, the listener as a little-endian UInt32, the value as UTF-8. (Read byte by byte: what
a page parses with every event is compiled where it is, not looked for among the methods
of Base, some of which a module interprets.)
"""
function dom_event(message::Vector{UInt8})
    length(message) >= 5 || error("a DOM event of the page has $(length(message)) bytes, not at least 5")
    listener = UInt32(message[2]) | UInt32(message[3]) << 8 | UInt32(message[4]) << 16 | UInt32(message[5]) << 24
    first(message) == UInt8('E') || error("expected a DOM event from the page")
    value = length(message) > 5 ? GC.@preserve(message, unsafe_string(pointer(message, 6), length(message) - 5)) : nothing
    return listener, value
end
