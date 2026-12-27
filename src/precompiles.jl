using PrecompileTools

"""
The frontend of a precompile workload ([`serve_workload`](@ref)): a protocol client
that stands where the page's JavaScript is. `frontend[observable] = payload` sends what
that JavaScript sends when it sets `observable`.

`transport` is what carries its messages: the websocket of a served app, or the channel
in which the messages of a hosting page arrive ([`WasmConnection`](@ref)). `sessions`
are those whose objects the page knows, the app's own first.
"""
struct WorkloadFrontend{T}
    transport::T
    sessions::Vector{Session}
end

Sockets.send(frontend::WorkloadFrontend{<:HTTP.WebSockets.WebSocket}, message::Dict{String, Any}) =
    HTTP.WebSockets.send(frontend.transport, MsgPack.pack(message))
Sockets.send(frontend::WorkloadFrontend{Channel{Vector{UInt8}}}, message::Dict{String, Any}) =
    put!(frontend.transport, MsgPack.pack(message))

"What the page sends when it has loaded `session`: the session then sends what it queued."
announce(frontend::WorkloadFrontend, session::Session) = send(frontend, Dict{String, Any}(
    "msg_type" => JSDoneLoading,
    "exception" => "nothing",
    "session" => session.id,
))

"The key under which the page of `frontend` knows `observable`, or `nothing` if no session sent it."
function registered_key(frontend::WorkloadFrontend, observable::Observable)
    for session in frontend.sessions
        key = cache_key(session, observable)
        value = @lock deletion_lock(session) get(session.session_objects, key, nothing)
        if (value isa CachedEntry ? value.object : value) === observable
            return key
        end
    end
    return nothing
end

function send_observable_update(frontend::WorkloadFrontend, key, payload)
    send(frontend, Dict{String,Any}("msg_type" => UpdateObservable, "id" => key, "payload" => payload))
    return payload
end

function Base.setindex!(frontend::WorkloadFrontend, payload, observable::Observable)
    key = registered_key(frontend, observable)
    isnothing(key) && error("the page does not have this observable: no session of the workload sent it")
    return send_observable_update(frontend, key, payload)
end

"""
    serve_workload(app::App; updates = Pair{Observable, Any}[])
    serve_workload(play, app::App)

Precompile-workload helper: serves `app` and exercises the serving stack the way a
real browser would, with a protocol client in the browser's place (session announce,
which runs `init_session` and flushes the queued init messages through the write path,
plus observable updates through the inbox/`process_message` path).

Intended for `PrecompileTools.@compile_workload` blocks of packages building
on Bonito (e.g. WGLMakie), so the serve path is compiled into their
pkgimage with all their own types and method extensions loaded — without
this, the first display at runtime pays several seconds of inference for
the listener/stream-handler/websocket-decoder task bodies.

How the app is served is that of the sessions this Bonito makes by default: on a
loopback server (page request, one asset request, a websocket client), or, where
sessions are served to the page that hosts Julia ([`WasmConnection`](@ref)), to a page
that is not there. The same workload so compiles what either kind of session runs.

`updates` are `observable => payload` pairs sent as frontend observable updates.
Without explicit updates, the loopback workload updates the first registered
integer observable. The Wasm workload also plays the registered page workloads
and operates widgets (see [`register_page_player!`](@ref) and [`operate`](@ref)).

`play(frontend)` is for a package whose JavaScript does more than set values: it plays
that part itself, in the order its page does (`frontend[observable] = payload`, see
[`WorkloadFrontend`](@ref)), and may wait for what the session answers in between.
"""
function serve_workload(app::App; updates = Pair{Observable, Any}[], precompile_workload = nothing)
    if SERVES_WASM || precompile_workload !== nothing
        connection = SERVES_WASM ? WasmConnection : WebSocketConnection
        return serve_widget_workload(app, connection; updates, precompile_workload)
    end
    return serve_workload(WebSocketConnection, app) do frontend
        sent = false
        for (observable, payload) in updates
            key = registered_key(frontend, observable)
            if key !== nothing
                send_observable_update(frontend, key, payload)
                sent = true
            end
        end
        if !sent && length(frontend.sessions) > 1
            sub = first(frontend.sessions)
            key = @lock deletion_lock(sub) begin
                findfirst(sub.session_objects) do value
                    (value isa CachedEntry ? value.object : value) isa Observable{Int}
                end
            end
            key === nothing || send_observable_update(frontend, key, 4)
        end
        return nothing
    end
end

function serve_widget_workload(app::App, connection; updates = Pair{Observable, Any}[], precompile_workload)
    widgets = Any[]
    return serve_workload(connection, noting_widgets(app, widgets)) do frontend
        for (observable, payload) in updates
            key = registered_key(frontend, observable)
            key === nothing || send_observable_update(frontend, key, payload)
        end
        if isempty(updates)
            # Mount figures before exercising the widgets that change them.
            foreach(play -> play(frontend), PAGE_PLAYERS)
            foreach(widget -> operate(frontend, widget), widgets)
        end
        if precompile_workload !== nothing
            session = first(frontend.sessions)
            set_metadata!(session, :precompile_frontend, frontend)
            precompile_workload(session)
        end
        return nothing
    end
end

serve_workload(app::App, ::WebWorker, js; precompile_workload = nothing) =
    serve_widget_workload(app, WasmConnection; precompile_workload)

"""
The functions that play, in a workload, the part of the JavaScript of what packages
put into a page: one for each such package, added with [`register_page_player!`](@ref).
"""
const PAGE_PLAYERS = Function[]

"""
    register_page_player!(play)

Have every `serve_workload(app)` call `play(frontend)` when the page has loaded the
app. This is for a package whose things in a page only do their work when the page's
JavaScript says so (a figure that Julia sends once the page has reported the size of
its canvas): `play` says it, for those of them the session of `frontend` shows, as
`frontend[observable] = payload` ([`WorkloadFrontend`](@ref)). An app with such a thing
then has what it does compiled by the workload that serves it, with no page there.

A package calls this in its `__init__`.
"""
function register_page_player!(play)
    play in PAGE_PLAYERS || push!(PAGE_PLAYERS, play)
    return
end

"Whether `x` is something of a page that a reader operates: a widget whose states the static export knows (`is_widget`), or a button."
is_operated(x) = is_widget(x)
is_operated(::Button) = true

"`app` with a handler that also notes what a reader operates in the page it returns, in `widgets`."
function noting_widgets(app::App, widgets::Vector{Any})
    return App(; app.title, app.indicator, app.loading_page, app.favicon) do session, target
        set_metadata!(session, :precompile_widgets, widgets)
        dom = app.handler(session, target)
        note_widgets!(widgets, dom)
        return dom
    end
end

function note_widgets!(widgets::Vector{Any}, dom)
    walk_dom(dom) do x
        is_operated(x) && !any(widget -> widget === x, widgets) && push!(widgets, x)
        return nothing
    end
    return nothing
end

"At most `places` of `values`, spread over all of them."
spread(values::AbstractVector, places::Int = 5) =
    values[unique(round.(Int, range(1, length(values); length = min(length(values), places))))]

"""
    page_states(widget) -> observable => payloads

What the page's JavaScript sets when a reader operates `widget`, with a few of the
values it sets: a slider at some of its places, a dropdown at every option, a checkbox
both ways. A widget of another package that takes part in the static export
(`is_widget`, `value_range`, `to_watch`) is set to some of the values it can have.
"""
page_states(slider::Slider) = slider.index => spread(collect(eachindex(slider.values[])))
page_states(dropdown::Dropdown) = dropdown.option_index => collect(eachindex(dropdown.options[]))
page_states(checkbox::Checkbox) = checkbox.value => [!checkbox.value[], checkbox.value[]]
page_states(button::Button) = button.value => [true]
page_states(widget) = to_watch(widget) => spread(collect(value_range(widget)))

"""
    operate(frontend::WorkloadFrontend, widget)

Do with `widget` what a reader does with it in the page ([`page_states`](@ref)), and
give the app the time to react: what that makes the app do is what the workload compiles.
"""
function operate(frontend::WorkloadFrontend, widget)
    observable, payloads = page_states(widget)
    for payload in payloads
        # (a value the page does not hold itself is one the app is given directly)
        key = registered_key(frontend, observable)
        if key === nothing
            observable[] = payload
        else
            send_observable_update(frontend, key, payload)
        end
        sleep(0.1)
    end
    return
end

serve_workload(play, app::App) = serve_workload(play, SERVES_WASM ? WasmConnection : WebSocketConnection, app)

"""
The `evaljs_value` round trip of a workload: compiles the evaljs/wait/fetch path. The
protocol client never answers, so this times out, by design. The Int timeout matters:
the runtime default is an Int, and the wait closure specializes on it.
"""
function unanswered_question(session::Session)
    try
        evaljs_value(session, js"1"; timeout = 1)
    catch e
        # Anything but the expected timeout is a real failure.
        (e isa ErrorException && e.msg == "Timed out") || rethrow()
    end
    return
end

function serve_workload(play, ::Type{<:FrontendConnection}, app::App)
    browser_display = nothing
    try
        # the same DisplayHandler/sub-session path `display(...)` takes at
        # runtime (this is what electron displays serve through), not a plain
        # app route. Creating/serving needs the singleton loopback server, so
        # this is inside the try too: a sandboxed/firewalled build can fail to
        # even `bind` loopback (`bind: permission denied`), and that must only
        # make us compile less, never fail the package build.
        browser_display = HTTPServer.BrowserDisplay(; open_browser = false)
        Base.display(browser_display, app)
        handler = browser_display.handler
        server = handler.server
        page = HTTP.get(HTTPServer.local_url(server, handler.route); retry = false)
        # one asset request compiles the asset-serving handler chain
        asset_url = match(r"http://[^\"]+/assets/[^\"]+", String(page.body))
        isnothing(asset_url) || HTTP.get(asset_url.match; retry = false)
        root = handler.session
        sub = app.session[]
        HTTP.WebSockets.open("ws://127.0.0.1:$(server.port)/$(root.id)") do ws
            frontend = WorkloadFrontend(ws, isnothing(sub) ? Session[root] : Session[sub, root])
            # announce root and sub session like the frontend does on load:
            # runs init_session server-side and flushes the queued init
            # messages through the websocket write path
            announce(frontend, root)
            isnothing(sub) || announce(frontend, sub)
            wait_for_ready(root) === :success || error("precompile root session did not open")
            isnothing(sub) || wait_for_ready(sub) === :success || error("precompile sub-session did not open")
            # observable updates compile the interaction hot path
            # (inbox reader -> process_message -> update_nocycle!)
            play(frontend)
            sleep(0.2)
            isnothing(sub) || unanswered_question(sub)
        end
    catch e
        # never fail a package build over this: sandboxed build environments
        # may forbid (even loopback) networking - the workload then simply
        # covers less
        @warn "precompile serve workload failed - skipping" exception = (e, catch_backtrace())
    finally
        isnothing(browser_display) || close(browser_display)
    end
    return
end

# To a page that is not there: nothing is bound and nothing can be refused, so what
# fails here is a failure of the workload.
function serve_workload(play, ::Type{WasmConnection}, app::App)
    messages = Channel{Vector{UInt8}}(Inf)
    host = OfflineWasmHost(messages, nothing)
    session = wasm_session(app, host)
    relaying = @async relay(session, messages)
    try
        frontend = WorkloadFrontend(messages, Session[session])
        announce(frontend, session)
        wait_for_ready(session) === :success || error("precompile page session did not open")
        play(frontend)
        sleep(0.2)
        unanswered_question(session)
    finally
        close(messages)
        wait(relaying)
    end
    return
end

@compile_workload begin
    # Render an app with the common widgets through the same path
    # `display`/`show(io, MIME"text/html"(), app)` takes at runtime.
    rows = Observable(["first", "second"])
    app = App(; title = "precompile") do session::Session
        slider = Slider(1:10)
        button = Button("press")
        textfield = TextField("text")
        checkbox = Checkbox(true)
        result = Observable(0.0)
        on(session, slider.value) do value
            result[] = value / 2
        end
        onjs(session, slider.value, js"x => x + 1")
        return DOM.div(
            DOM.h1("Bonito"),
            Bonito.Card(DOM.div(slider, button, textfield, checkbox, result)),
            KeyedList(rows),
        )
    end
    # Everything below needs Bonito's singleton loopback server (`show`,
    # `Session()` and `serve_workload` all resolve `default_connection()` ->
    # `get_server()`, which binds a listener). A sandboxed or firewalled build
    # environment can forbid even loopback binds — surfacing as
    # `bind: permission denied` (errno EACCES, which is *not* EADDRINUSE, so
    # `try_listen` rethrows it). That must only make us compile less, never
    # fail the whole package's precompilation, so guard the networking workload
    # and always run `cleanup_globals()` afterwards.
    try
        show(IOBuffer(), MIME"text/html"(), app)
        # What every keyed list shares is compiled by one that inserts, moves and removes.
        rows[] = ["third", "second", "first"]
        rows[] = ["first"]

        # Serve the app over a real loopback request and websocket exchange (like
        # HTTP.jl's own workload does): the listener/stream-handler/websocket-
        # decoder task bodies only compile when a request actually arrives.
        serve_workload(app)

        # The binary websocket message path: this is what a live browser
        # connection compiles on its first message exchange. (`sess`, not `session`:
        # the latter shadows Bonito's `session` function, tripping a soft-scope
        # warning inside the `@compile_workload` block.)
        sess = Session()
        payload = Dict{Symbol, Any}(
            :f32 => rand(Float32, 8),
            :f64 => rand(Float64, 8),
            :i32 => Int32[1, 2, 3],
            :u8 => UInt8[0x1, 0x2],
            :str => "hello",
            :bool => true,
            :obs => Observable(rand(Float32, 4)),
            :nested => Dict{Symbol, Any}(:a => 1, :b => [1.0, 2.0], :c => nothing),
            :vec => Any[1, "two", 3.0],
        )
        Bonito.serialize_binary(sess, payload)
        Bonito.serialize_binary(Bonito.SerializedMessage(sess, payload))
        close(sess)
    catch e
        @warn "Bonito precompile networking workload failed - skipping (the \
               serve/websocket paths just won't be precompiled). Usually a \
               sandboxed or firewalled build environment forbidding loopback \
               binds; safe to ignore." exception = (e, catch_backtrace())
    finally
        # Cleanup globals to avoid serializing stale state (servers, sessions,
        # tasks). Also shuts down the Reseau IO poller on HTTP.jl 2.x, without
        # which the precompile process never exits.
        Bonito.cleanup_globals()
    end
    nothing
end

# Electron cannot run while precompiling, so the electron display entry
# point is compiled via a directive (it is the first thing a WGLMakie
# display hits at runtime).
precompile(Base.display, (HTTPServer.ElectronDisplay, App))
