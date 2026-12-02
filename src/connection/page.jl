"""
    PageHost(post, messages, object_url)
    PageHost()

The page that hosts this Julia, for sessions whose frontend it is ([`PageConnection`](@ref)):
Julia that was compiled to WebAssembly and runs in the page it serves (Whisk.jl).

- `post(bytes::Array)` hands the bytes of an array of plain numbers to the page, which
  copies them before `post` returns,
- `messages()` is the `Channel{Vector{UInt8}}` of what the page sends,
- `object_url(bytes::Vector{UInt8}, mime::String)` publishes bytes for the page and
  returns the URL it loads them from.

`PageHost()` is a page that is not there: nothing is handed on, no message arrives and
the URLs lead nowhere. That is what a precompile workload serves to.

The functions are stored untyped, so that a session has the same type whoever its host
is: what a workload compiles for a page that is not there is what a page finds compiled.
"""
struct PageHost
    post::Function
    messages::Function
    object_url::Function
end

function PageHost()
    absent = Channel{Vector{UInt8}}(0)
    return PageHost(Returns(nothing), Returns(absent), (bytes, mime) -> "about:blank")
end

"""
    PageConnection(host = PageHost())

The connection of a session whose frontend is the page that hosts this Julia
([`PageHost`](@ref)). There is no socket and no server: messages are handed over by
the host, and assets become URLs of the browser ([`PageAssets`](@ref)).

It is the default connection where the preference `page_connection` of Bonito is set,
which the build of a module sets for the packages it compiles (see [`serves_page`](@ref)).

The hosting page provides `window.whisk` with `post(bytes)`, `receive(bytes)` and the
array `early`, and gets three kinds of messages, told apart by their first byte: the
page to show (`P`, [`serve_page`](@ref)), Bonito's binary messages (`B`), and a large
one in pieces (`S` with their number as a little-endian `UInt32`, then each piece as a
message of its own, which the page joins): so what a message holds is not copied in
Julia ([`PackedMessage`](@ref)).
"""
mutable struct PageConnection <: FrontendConnection
    const host::PageHost
    open::Bool
end
PageConnection(host::PageHost = PageHost()) = PageConnection(host, true)

Base.isopen(connection::PageConnection) = connection.open
Base.close(connection::PageConnection) = (connection.open = false; nothing)

function Base.write(connection::PageConnection, bytes::AbstractVector{UInt8})
    connection.host.post(UInt8[UInt8('B'); bytes])
    return nothing
end

function Base.write(connection::PageConnection, message::PackedMessage)
    if sizeof(message) < PIECE_SIZE
        connection.host.post(Vector{UInt8}(PackedMessage(vcat(Array[UInt8[UInt8('B')]], message.pieces))))
    else
        connection.host.post(UInt8[UInt8('S'); reinterpret(UInt8, UInt32[length(message.pieces)])])
        foreach(connection.host.post, message.pieces)
    end
    return nothing
end

function serialize_binary(::PageConnection, message::SerializedMessage)
    return message.compression ? serialize_binary(message) : PackedMessage(message)
end

function setup_connection(session::Session{PageConnection})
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
    PageAssets(host = PageHost())

The assets of a session whose frontend is the page that hosts this Julia. There is no
server to load them from, and a page cannot take megabytes of them inline, so each one
is handed to the host, which gives it a URL of the browser's.
"""
struct PageAssets <: AbstractAssetServer
    host::PageHost
    urls::Dict{String,String}       # of the assets published so far, by their key
end
PageAssets(host::PageHost = PageHost()) = PageAssets(host, Dict{String,String}())

# sessions and their sub-sessions share the published assets
Base.similar(assets::PageAssets) = assets
setup_asset_server(::PageAssets) = nothing

function url(assets::PageAssets, asset::AbstractAsset)
    is_online(asset) && return online_path(asset)
    return get!(assets.urls, unique_file_key(asset)) do
        assets.host.object_url(proxy_asset_bytes(asset), proxy_asset_mime(asset))::String
    end
end

# A page with Julia in it needs no recorded states: every state is computed when it is
# asked for.
record_states(session::Session{PageConnection}, dom::Hyperscript.Node) = jsrender(session, dom)

"""
    page_session(app::App, host = PageHost()) -> Session

Render `app` for the page of `host` and hand it the page; returns the app's session.
"""
function page_session(app::App, host::PageHost = PageHost())
    # no compression: zlib is not part of a module's runtime
    session = Session(PageConnection(host); asset_server = PageAssets(host), compression_enabled = false)
    session.title = app.title
    dom = rendered_dom(session, app)
    dom isa Hyperscript.Node || (dom = DOM.div(dom))
    page = IOBuffer()
    write(page, 'P')
    page_html(page, session, dom; favicon = app.favicon)
    host.post(take!(page))
    return session
end

"""
    serve_page(app::App, host::PageHost)
    serve_page(loaded, app::App, host::PageHost)

Render `app`, hand the page to the page of `host`, and pass the page's messages to the
app's session: until the host's messages end, which is when the page is closed.

`loaded(session)` is called, in a task of its own, when the page has loaded the app:
the place to start what the reader should find running.
"""
function serve_page(loaded, app::App, host::PageHost)
    session = page_session(app, host)
    Base.errormonitor(@async begin
        wait_for_ready(session) === :success && loaded(session)
    end)
    return relay_page(session, host)
end

"Pass what the page of `host` sends to `session` until its messages end, and close the session."
function relay_page(session::Session{PageConnection}, host::PageHost)
    for message in host.messages()
        put!(session.inbox, message)
    end
    close(session)
    return nothing
end
serve_page(app::App, host::PageHost) = serve_page(Returns(nothing), app, host)
