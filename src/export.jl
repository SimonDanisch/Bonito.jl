import Observables: observe

is_independant(x) = true
is_widget(x) = false
needs_post_notify(x) = false
function post_notify_callback end
function value_range end
function update_value!(x, value) end

function extract_widgets(dom_root)
    result = Base.IdSet()
    post_notify = Base.IdSet()
    walk_dom(dom_root) do x
        is_widget(x) && push!(result, x)
        needs_post_notify(x) && push!(post_notify, x)
    end
    return collect(result), collect(post_notify)
end

to_watch(x) = observe(x)

# Implement interface for slider!
is_widget(::Slider) = true
value_range(slider::Slider) = slider.values[]
to_watch(slider::Slider) = slider.value

# Implement interface for Dropdown

is_widget(::Dropdown) = true
value_range(d::Dropdown) = 1:length(d.options[])
to_watch(d::Dropdown) = d.option_index

is_widget(::Checkbox) = true
value_range(::Checkbox) = [true, false]
to_watch(d::Checkbox) = d.value

function do_session(f, session)
    s = session
    while !isnothing(s.parent)
        f(s)
        s = s.parent
    end
    f(s)
    # if we're recording for a subsession, we need to apply the operations to both sessions
    for (id, c) in session.children
        f(c)
    end
end

struct IgnoreObsUpdates <: Function
    widget_ids::Set{String}
end

function (ignore::IgnoreObsUpdates)(msg)
    # Observable update messages use String keys (see `JSUpdateObservable`).
    if get(msg, "msg_type", nothing) == UpdateObservable
        # Ignore all messages that directly update the observable we watch
        # because otherwise, that will trigger itself recursively, once those messages are applied
        # via `$(wid).on(x=> ....)`
        get(msg, "id", nothing) in ignore.widget_ids && return true
    end
    return false
end

function record_values(f, session, widget_ids)
    ignore = IgnoreObsUpdates(widget_ids)
    do_session(session) do s
        s.ignore_message[] = ignore
        empty!(s.message_queue)
    end
    try
        f()
        yield()
        messages = SerializedMessage[]
        do_session(session) do s
            append!(messages, s.message_queue)
        end
        return messages
    finally
        # Previously this swallowed the error (showerror to stderr +
        # implicit `return nothing`), so a failure here surfaced downstream as
        # an unrelated MethodError on `nothing` that masked the real cause. Let
        # the exception propagate to the caller (which logs it with full
        # context and `continue`s) by only doing cleanup in `finally`.
        do_session(session) do s
            s.ignore_message[] = (msg)-> false
            empty!(s.message_queue) # remove all recorded messages
        end
    end
end

function while_disconnected(f, session::Session)
    if isopen(session)
        error("Session shouldn't be open")
    end
    f()
end


"""
    generate_state_key(values)

Generate a consistent key for state values that works identically in Julia and JavaScript.
Handles Float64 values specially to ensure consistent string representation.
"""
function generate_state_key(v)
    if v isa AbstractFloat
        # Format floats to ensure consistency between Julia and JavaScript
        # Round to 6 significant digits and remove trailing zeros
        if isnan(v)
            return "NaN"
        elseif isinf(v)
            return v > 0 ? "Infinity" : "-Infinity"
        else
            # Format with up to 6 decimal places, removing trailing zeros
            formatted = string(round(v, digits=6))
            # Remove trailing zeros after decimal point
            if occursin(".", formatted)
                formatted = rstrip(rstrip(formatted, '0'), '.')
            end
            return formatted
        end
    else
        # For other types, use string representation
        return string(v)
    end
end

"""
    record_states(session::Session, dom::Hyperscript.Node; outputs = nothing)

Records widget states and their UI updates for offline/static HTML export. This function captures how the UI changes in response to widget interactions, allowing exported HTML to remain interactive without a Julia backend.

`outputs` lets an ahead-of-time exporter find the observables whose updates it
should compile. It can be a tuple of output bindings or a function that returns
them after rendering. Ordinary state recording still captures the full DOM.

## How it works

Each widget's states are recorded independently:
- The function finds all widgets in the DOM that implement the widget interface
- For each widget, it records the UI updates triggered by each possible state
- The resulting state map is embedded in the exported HTML

## Widget Interface

To make a widget recordable, implement these methods:

```julia
is_widget(::YourWidget) = true                    # Marks the type as a recordable widget
value_range(w::YourWidget) = [...]                 # Returns all possible states
to_watch(w::YourWidget) = w.observable             # Returns the observable to monitor
```

## Limitations

!!! warning "Experimental Feature"
    - **Large file sizes**: Recording all states can significantly increase HTML size
    - **Independent states only**: Widgets are recorded independently. Computed observables that depend on multiple widgets won't update correctly in the exported HTML
    - **Performance**: Not optimized for large numbers of widgets or states

## Example

```julia
# This will work - independent widgets
s = Slider(1:10)
c = Checkbox(true)
record_states(session, DOM.div(s, c))

# This won't fully work - dependent computed observable
combined = map((s,c) -> "Slider: \$s, Checkbox: \$c", s.value, c.value)
record_states(session, DOM.div(s, c, combined))  # combined won't update
```
"""
function record_states(session::Session, dom::Hyperscript.Node; outputs = nothing)
    capture = get_metadata(session, :record_widget_graph, nothing)
    capture === nothing || return capture(session, dom, outputs)
    get_metadata(session, :wasm_export_preview, false) && return jsrender(session, dom)
    widgets, post_notify = extract_widgets(dom)
    rendered = jsrender(session, dom)
    # We'll mess with the message_queue to record the statemap
    # So we copy the current message queue and disconnect the session!
    # we need to serialize the message so that all observables etc are registered
    # TODO, this is a bit of a bad design, since we mixed serialization with session resource registration
    # Which makes sense in most parts, but breaks together, e.g. here
    session_states = Dict{String, SerializedMessage}()
    do_session(session) do s
        session_states[s.id] = SerializedMessage(s, fused_messages!(s))
    end

    # Record states for each widget independently
    widget_observables = to_watch.(widgets)
    post_notify_callbacks = post_notify_callback.(post_notify)
    widget_statemaps = Dict{String, Dict{String, Vector{SerializedMessage}}}()

    while_disconnected(session) do
        for (widget, obs) in zip(widgets, widget_observables)
            widget_id = obs.id
            widget_statemap = Dict{String, Vector{SerializedMessage}}()
            widget_id_set = Set([widget_id])

            saved_value = obs[]
            saved_in_range = false
            restored = false

            function record_state(state)
                obs.val = state
                key = generate_state_key(state)
                try
                    widget_statemap[key] = record_values(session, widget_id_set) do
                        notify(obs)
                        for f in post_notify_callbacks
                            f()
                        end
                    end
                    return true
                catch e
                    @warn "Error while recording state $key for widget $widget_id" exception=(e, Base.catch_backtrace())
                    return false
                end
            end

            try
                # Equality-filtered outputs may emit no updates if we record
                # the starting value before the widget has moved. Record the
                # return to that value after the other states.
                for state in value_range(widget)
                    if isequal(state, saved_value)
                        saved_in_range = true
                    else
                        record_state(state)
                    end
                end
                restored = saved_in_range && record_state(saved_value)
            finally
                if !restored || obs[] !== saved_value
                    obs[] = saved_value
                end
            end

            widget_statemaps[widget_id] = widget_statemap
        end
    end

    do_session(session) do s
        if haskey(session_states, s.id)
            push!(s.message_queue, session_states[s.id])
        end
    end
    asset = BinaryAsset(session, widget_observables)
    statemap_script = js"""
    $(asset).then(binary => {
        const widget_statemaps = $(widget_statemaps)
        console.log('Widget statemaps:', widget_statemaps)
        const observables = Bonito.decode_binary(binary, $(session.compression_enabled));
        // Set up individual listeners for each observable
        observables.forEach((obs, idx) => {
            obs.on(value => {
                const obs_states = widget_statemaps[obs.id]
                const key = Bonito.generate_state_key(value);
                const messages = obs_states[key];
                if (messages){
                    messages.forEach(Bonito.process_message)
                }
            });
        });

    })
    """
    evaljs(session, statemap_script)
    return rendered
end

"""
    export_standaloneexport_standalone(
        app::App, folder::String;
        clear_folder=false, write_index_html=true,
        absolute_urls=false, content_delivery_url="file://" * folder * "/",
        single_html=false)

Exports the app defined by `app::Application` with all its assets to `folder`.
Will write the main html out into `folder/index.html`.
Overwrites all existing files!
If this gets served behind a proxy, set `absolute_urls=true` and
set `content_delivery_url` to your proxy url.
If `clear_folder=true` all files in `folder` will get deleted before exporting again!
`single_html=true` will write out a single html instead of writing out JS depencies as separate files.
"""
function export_standalone(app::App, folder::String;
        clear_folder=false, write_index_html=true,
        absolute_urls=false, content_delivery_url="file://" * folder * "/",
        single_html=false
    )
    error("export_standalone is deprecated, please use export_static")
end

function create_session(connection, asset_server, session::Nothing)
    actual_connection = connection === nothing ? NoConnection() : connection
    actual_asset_server = asset_server === nothing ? NoServer() : asset_server
    return Session(actual_connection; asset_server=actual_asset_server)
end

create_session(::Nothing, ::Nothing, session::Session) = session

function create_session(connection, asset_server, session::Session)
    error("If providing a session, you can't provide connection or asset_server!
        Found: $(typeof(connection)), $(typeof(asset_server))")
end

create_session(connection::WasmConnection, ::Nothing, ::Nothing) = wasm_page_session(connection)

"""
    export_static(html_file::Union{IO, String}, app::App)
    export_static(folder::String, routes::Routes)

Export an app with its assets, or all routes to `folder`. Dispatch on the
session after creating it so a connection can supply its own export.
For a Wasm export, `precompile_workload` names a function from the app's source
that receives the recording session after the default widget workload.
"""
function export_static(destination::Union{String,IO}, app::App;
                       asset_server=nothing, connection=nothing, session=nothing,
                       precompile_workload=nothing)
    actual_session = create_session(connection, asset_server, session)
    try
        if precompile_workload !== nothing
            return export_static(actual_session, destination, app; precompile_workload)
        end
        return export_static(actual_session, destination, app)
    finally
        session === nothing && close(actual_session)
    end
end

function export_static(session::Session, html_file::String, app::App; precompile_workload=nothing)
    precompile_workload === nothing || throw(ArgumentError("precompile_workload requires a Wasm export"))
    return open(html_file, "w") do io
        export_static(session, io, app)
    end
end

function export_static(session::Session, html_io::IO, app::App; precompile_workload=nothing)
    precompile_workload === nothing || throw(ArgumentError("precompile_workload requires a Wasm export"))
    session.title = app.title
    page_html(html_io, session, app)
    return session
end

export_asset_server(connection, folder) = AssetFolder(folder, "")
export_asset_server(::WasmConnection, folder) = nothing

function export_static(folder::String, routes::Routes; connection=nothing, asset_server=nothing,
                       precompile_workload=nothing)
    assets = isnothing(asset_server) ? export_asset_server(connection, folder) : asset_server
    session = create_session(connection, assets, nothing)
    try
        if precompile_workload !== nothing
            return export_static(session, folder, routes; precompile_workload)
        end
        return export_static(session, folder, routes)
    finally
        close(session)
    end
end

function export_static(session::Session, folder::String, routes::Routes; precompile_workload=nothing)
    precompile_workload === nothing || throw(ArgumentError("precompile_workload requires a Wasm export"))
    mkpath(folder)
    assets = session.asset_server
    for (route, app) in routes.routes
        startswith(route, "/") && (route = route[2:end])
        dir = joinpath(folder, route)
        html_file = normpath(joinpath(dir, "index.html"))
        mkpath(dirname(html_file))
        try
            if assets isa AssetFolder
                assets.current_dir = dir
            end
            route_session = Session(connection(session); asset_server=assets)
            try
                export_static(route_session, html_file, app)
            finally
                close(route_session)
            end
        catch e
            @error "Failed to export route $route" exception=(e, catch_backtrace())
        end
    end
    return nothing
end
