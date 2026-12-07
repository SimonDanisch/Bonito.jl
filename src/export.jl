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
    record_states(session::Session, dom::Hyperscript.Node)

Records widget states and their UI updates for offline/static HTML export. This function captures how the UI changes in response to widget interactions, allowing exported HTML to remain interactive without a Julia backend.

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
function record_states(session::Session, dom::Hyperscript.Node)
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
        for (widget_idx, (widget, obs)) in enumerate(zip(widgets, widget_observables))
            widget_id = obs.id
            widget_statemap = Dict{String, Vector{SerializedMessage}}()
            widget_id_set = Set([widget_id])

            # Snapshot the current value so we can restore it after
            # sweeping through `value_range` — otherwise every widget
            # observable is silently left holding `last(value_range(widget))`
            # once export finishes.
            saved_value = obs.val

            # Record each state for this widget
            try
                for state in value_range(widget)
                    # Set this widget to the state we want to record
                    obs.val = state
                    # Use generate_state_key for consistency with JavaScript
                    key = generate_state_key(state)
                    try
                        widget_statemap[key] = record_values(session, widget_id_set) do
                            notify(obs)
                            for f in post_notify_callbacks
                                f()
                            end
                        end
                    catch e
                        @warn "Error while recording state $key for widget $widget_id" exception=(e, Base.catch_backtrace())
                        continue
                    end
                end
            finally
                # Restore the widget to its pre-export value (notify so any
                # Julia-side derived observables recompute).
                obs[] = saved_value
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

"Whether this connection supplies its own build for a static export."
custom_static_export(connection) = false


"""
    export_static(html_file::Union{IO, String}, app::App)
    export_static(folder::String, routes::Routes)

Exports the app defined by `app` with all its assets a single HTML file.
Or exports all routes defined by `routes` to `folder`.
"""
function export_static(html_file::String, app::App;
        asset_server=nothing,
        connection=nothing,
        session=nothing)

    if custom_static_export(connection)
        session === nothing && asset_server === nothing ||
            throw(ArgumentError("the export connection creates its own sessions and asset server"))
        return export_static(html_file, app, connection)
    end
    # Create session if not provided, ignoring asset_server and connection when session is given
    actual_session = create_session(connection, asset_server, session)
    try
        open(html_file, "w") do io
            export_static(io, app; session=actual_session)
        end
    finally
        # Only close session if we created it ourselves
        if session === nothing
            close(actual_session)
        end
    end
    return actual_session
end

function export_static(html_io::IO, app::App;
        asset_server=nothing,
        connection=nothing,
        session=nothing)
    custom_static_export(connection) &&
        throw(ArgumentError("this export connection needs a destination directory"))
    # Create session if not provided, ignoring asset_server and connection when session is given
    actual_session = create_session(connection, asset_server, session)
    try
        actual_session.title = app.title
        page_html(html_io, actual_session, app)
    finally
        # Only close session if we created it ourselves and there's an error
        if session === nothing
            close(actual_session)
        end
    end

    return actual_session
end

function export_static(folder::String, routes::Routes; connection=nothing, asset_server=nothing)
    if custom_static_export(connection)
        asset_server === nothing || throw(ArgumentError("the export connection creates its own asset server"))
        return export_static(folder, routes, connection)
    end
    isdir(folder) || mkpath(folder)

    # Set defaults for routes export
    actual_connection = connection === nothing ? NoConnection() : connection
    actual_asset_server = asset_server === nothing ? AssetFolder(folder, "") : asset_server

    for (route, app) in routes.routes
        startswith(route, "/") && (route = route[2:end])
        dir = joinpath(folder, route)
        html_file = normpath(joinpath(dir, "index.html"))
        isdir(dirname(html_file)) || mkpath(dirname(html_file))

        try
            # Update asset server directory if it's an AssetFolder
            if actual_asset_server isa AssetFolder
                actual_asset_server.current_dir = dir
            end

            # Create session for this route
            route_session = Session(actual_connection; asset_server=actual_asset_server)
            # We pass `session=...`, so the inner `export_static` won't
            # close it for us — close it here, otherwise every route leaks a
            # Session (and its listeners) for the life of the process.
            try
                export_static(html_file, app; session=route_session)
            finally
                close(route_session)
            end
        catch e
            @error "Failed to export route $route" exception=(e, Base.catch_backtrace())
            continue
        end
    end
end
