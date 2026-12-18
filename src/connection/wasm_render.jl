# Direct DOM operations used by Bonito's renderers when Julia runs on the page thread.
dom_renderer(connection::WasmConnection) = connection.dom
page_dom(session::Session) = dom_renderer(connection(session))::WasmDOM

"A handle to a node in the browser DOM."
struct PageNode
    handle::Int32
end

render_node(dom::WasmDOM, session::Session, node::Node) = PageNode(build!(session, dom, node))

"""
    build!(session, dom, node) -> handle

Make the page's element of `node`, with its attributes and children.
"""
function build!(session::Session, dom::WasmDOM, node::Node)
    element = element!(dom, Hyperscript.tag(node))
    for (name, value) in Hyperscript.attrs(node)
        # (text, the most common value, without a dispatch)
        value isa String ? operate!(dom, DOMOperation.SETATTRIBUTE, element, name, value) :
                           attribute!(session, dom, element, name, value)
    end
    for child in Hyperscript.children(node)
        # (nodes and text, the most common children, without a dispatch; what another
        # child is shown as is dispatched, and gives a handle too)
        shown = child isa Hyperscript.Node{Hyperscript.HTMLSVG} ? build!(session, dom, child) :
                child isa String ? textnode!(dom, child) : shown!(session, dom, child)::Int32
        shown == 0 || append_child(dom, element, shown)
    end
    isempty(dom.bindings) || bind!(dom, node, element)
    return element
end

"""
    shown!(session, dom, x) -> handle

The handle of the page's node that shows `x`, made now (0: nothing to show): what `x` is
rendered as (`jsrender`) where it is not a node or text already.
"""
shown!(session::Session, dom::WasmDOM, node::Node) = build!(session, dom, node)
shown!(::Session, ::WasmDOM, node::PageNode) = node.handle
shown!(::Session, ::WasmDOM, ::Nothing) = Int32(0)
shown!(::Session, dom::WasmDOM, x::Union{AbstractString,Number,Symbol}) = textnode!(dom, string(x))
function shown!(session::Session, dom::WasmDOM, x)
    rendered = jsrender(session, x)
    rendered === x && error("a session on the page's thread cannot show a $(typeof(x)) yet")
    return shown!(session, dom, rendered)::Int32
end

# What is to be done with the element of `node`, now that it exists (`bindings`)
function bind!(dom::WasmDOM, node::Node, element::Int32)
    bindings = pop!(dom.bindings, node, nothing)
    bindings === nothing || foreach(bind -> bind(element), bindings)
    return nothing
end

"""
An observable is shown as its value. Text (a string, a number, a symbol) is a text node
whose value changes with it; anything else is rendered into a place of its own, and
rendered anew when it changes.
"""
function render_observable(dom::WasmDOM, session::Session, observable::Observable)
    scope = current_scope(dom)
    value = observable[]
    if eltype(observable) <: Union{AbstractString,Number,Symbol}
        node = textnode!(dom, string(value))
        push!(scope.observers, on(observable) do value
            operate!(dom, DOMOperation.SETTEXT, node, string(value))
        end)
        return PageNode(node)
    end
    place = render_node(dom, session, DOM.span(; style="display: contents"))
    inner = child_scope!(scope)
    append_child(session, place, value, inner)
    push!(scope.observers, on(observable) do value
        update_session_dom!(session, place, value, inner)
    end)
    return place
end

append_child(dom::WasmDOM, parent::Int32, child::Int32) =
    operate!(dom, DOMOperation.APPEND, parent, child)
insert_child!(dom::WasmDOM, parent::Int32, child::Int32, after::Int32) =
    operate!(dom, DOMOperation.INSERTAFTER, parent, child, after)
remove_child!(dom::WasmDOM, child::Int32) = operate!(dom, DOMOperation.REMOVE, child)

function append_child(session::Session, parent::PageNode, value, scope::WasmScope = current_scope(page_dom(session)))
    dom = page_dom(session)
    child = within(() -> shown!(session, dom, value), dom, scope)::Int32
    child == 0 || append_child(dom, parent.handle, child)
    return PageNode(child)
end

function update_session_dom!(session::Session, parent::PageNode, value, scope::WasmScope)
    dom = page_dom(session)
    operate!(dom, DOMOperation.CLEAR, parent.handle)
    release!(dom, scope)
    return append_child(session, parent, value, scope)
end

struct WasmKeyedChildren
    session::Session
    dom::WasmDOM
    container::PageNode
    scope::WasmScope
    children::Dict{String,Tuple{Int32,WasmScope}}
end

# Move surviving children into their final relative order before inserting new ones.
# Each insert can then refer to its actual predecessor, including another new child.
function diff_keyed_list(old_keys::Vector{String}, new_keys::Vector{String})
    new_set = Set(new_keys)
    old_positions = Dict(key => i for (i, key) in enumerate(old_keys))
    removes = [key for key in old_keys if key ∉ new_set]
    inserts = Tuple{String,Union{String,Nothing}}[]
    survivors = String[]
    positions = Int[]
    previous = nothing
    for key in new_keys
        position = get(old_positions, key, 0)
        if position == 0
            push!(inserts, (key, previous))
        else
            push!(survivors, key)
            push!(positions, position)
        end
        previous = key
    end

    moves = Tuple{String,Union{String,Nothing}}[]
    if !issorted(positions)
        # Keep a longest increasing subsequence of old positions in place.
        # Moving every other survivor is sufficient and avoids remounting it.
        retained = retained_keyed_positions(positions)
        previous = nothing
        for (i, key) in enumerate(survivors)
            retained[i] || push!(moves, (key, previous))
            previous = key
        end
    end
    return (; inserts, removes, moves)
end

function retained_keyed_positions(positions::Vector{Int})
    tails = Int[]
    predecessors = zeros(Int, length(positions))
    for index in eachindex(positions)
        length_index = searchsortedfirst(tails, index; by = i -> positions[i])
        if length_index > 1
            predecessors[index] = tails[length_index - 1]
        end
        if length_index > length(tails)
            push!(tails, index)
        else
            tails[length_index] = index
        end
    end
    retained = falses(length(positions))
    index = last(tails)
    while index != 0
        retained[index] = true
        index = predecessors[index]
    end
    return retained
end

function render_keyed_list(dom::WasmDOM, session::Session, list::KeyedList{T}) where {T}
    node = render_node(dom, session, keyed_container(list.container))
    target = WasmKeyedChildren(session, dom, node, current_scope(dom), Dict{String,Tuple{Int32,WasmScope}}())
    previous_keys = String[]
    observer = on(list.items; update=true) do items
        keys = String[]
        by_key = Dict{String,T}()
        for item in items
            key = string(list.keyfn(item))
            haskey(by_key, key) && continue
            by_key[key] = item
            push!(keys, key)
        end
        previous_keys == keys && return nothing
        change = diff_keyed_list(previous_keys, keys)
        for key in change.removes
            remove_child!(target, key)
        end
        for (key, after) in change.moves
            move_child!(target, key, after)
        end
        for (key, after) in change.inserts
            insert_child!(target, key, after, by_key[key])
        end
        previous_keys = keys
        return nothing
    end
    push!(current_scope(dom).observers, observer)
    return node
end

child_handle(children::WasmKeyedChildren, key::String) = first(children.children[key])
child_handle(::WasmKeyedChildren, ::Nothing) = Int32(0)

function remove_child!(children::WasmKeyedChildren, key)
    node, scope = pop!(children.children, key)
    remove_child!(children.dom, node)
    delete!(children.scope.children, scope)
    release!(children.dom, scope)
    return nothing
end

function move_child!(children::WasmKeyedChildren, key, after)
    insert_child!(children.dom, children.container.handle, child_handle(children, key), child_handle(children, after))
    return nothing
end

function insert_child!(children::WasmKeyedChildren, key, after, widget)
    dom = children.dom
    scope = child_scope!(children.scope)
    node = try
        within(dom, scope) do
            child = shown!(children.session, dom, widget)::Int32
            return child == 0 ? textnode!(dom, "") : child
        end
    catch
        delete!(children.scope.children, scope)
        release!(dom, scope)
        rethrow()
    end
    children.children[key] = (node, scope)
    insert_child!(dom, children.container.handle, node, child_handle(children, after))
    return nothing
end

"""
    attribute!(session, dom, element, name, value)

Give `element` the attribute `name`: text, a boolean (there or not), an observable's
value for as long as it is shown, styles, or what an event does (a
[`JSCallback`](@ref), or JavaScript).
"""
# (anything else as text, as Bonito's `attribute_render` has it)
attribute!(::Session, dom::WasmDOM, element::Int32, name::String, value) =
    operate!(dom, DOMOperation.SETATTRIBUTE, element, name, string(value))
attribute!(::Session, dom::WasmDOM, element::Int32, name::String, value::Bool) =
    operate!(dom, DOMOperation.SETFLAG, element, name, value)
attribute!(::Session, ::WasmDOM, ::Int32, ::String, ::Nothing) = nothing
attribute!(session::Session, dom::WasmDOM, element::Int32, name::String, asset::AbstractAsset) =
    operate!(dom, DOMOperation.SETATTRIBUTE, element, name, url(session, asset))

function attribute!(session::Session, dom::WasmDOM, element::Int32, name::String, observable::Observable)
    # (a property of the element, which the attribute only starts with)
    set(value) = name in ("value", "checked", "selectedIndex") && !(value isa Bool) ?
                 operate!(dom, DOMOperation.SETPROPERTY, element, name, string(value)) :
                 attribute!(session, dom, element, name, value)
    set(observable[])
    push!(current_scope(dom).observers, on(set, observable))
    return nothing
end

# Styles become classes, whose rules the page gets once, as Bonito's own pages have them
# (`render_stylesheets!`)
function attribute!(session::Session, dom::WasmDOM, element::Int32, name::String, styles::Union{Styles,CSS})
    name == "style" || error("`Styles(...)` can only be used for the style attribute, not for `$name`")
    for css in (styles isa CSS ? (styles,) : values(styles.styles))
        placeholder = "\x1fbonito-class\x1f"
        rule = sprint(render_style, session, "." * placeholder, css)
        class = "bs-" * first(hash_content(rule), 16)
        if !(class in dom.styles)
            push!(dom.styles, class)
            operate!(dom, DOMOperation.STYLE, 0, replace(rule, placeholder => class))
        end
        operate!(dom, DOMOperation.ADDCLASS, element, class)
    end
    return nothing
end

function attribute!(session::Session, dom::WasmDOM, element::Int32, name::String, callback::Union{JSCallback,JSCode})
    startswith(name, "on") || error("what an event does is the attribute of the event (`onclick`), not of `$name`")
    listen!(dom, element, name[3:end], compile_js_callback(session, callback)::PageListener)
    return nothing
end

# What a JS callback is on the page's thread: what Julia does when the event arrives.
# (on the page's thread the Julia function runs, also where the Callback has JavaScript)
compile_js_callback(::MainThread, ::Session, callback::Callback) = PageListener(1, false, callback.f)

"How a listener on the page's thread gets what an event tells ([`EventValue`](@ref)): what the page sends, and what Julia makes of it."
page_value(::TargetValue) = (1, text -> something(text, ""))
page_value(::TargetChecked) = (2, text -> text == "true")
page_value(::TargetNumber) = (1, text -> something(tryparse(Float64, something(text, "")), NaN))
page_value(::TargetIndex) = (3, text -> parse(Int, text) + 1)
page_value(::TargetFiles) = (4, text -> text === nothing ? String[] : String.(split(text, '\n')))
page_value(value) = (0, Returns(value))

function compile_js_callback(::MainThread, ::Session, notify::Notify)
    what, value = page_value(notify.value)
    observable = notify.observable
    set = notify.only_changed ? (text -> (new = value(text); observable[] == new || (observable[] = new))) :
                                (text -> observable[] = value(text))
    return PageListener(what, notify.stop_propagation, set)
end

compile_js_callback(::MainThread, ::Session, ::StopPropagation) = PageListener(0, true, Returns(nothing))

compile_js_callback(::MainThread, ::Session, code::JSCode) =
    error("JavaScript is not run yet by a session on the page's thread (`$(first(string(code), 80))`); use a `JSCallback`")

# A JS callback run when an observable changes, for a node: on the page's thread, what is
# done with the node's element once it exists, for as long as it is shown.
function bind_callback!(dom::WasmDOM, session::Session, observable::Observable, set::SetText)
    bind = function (element)
        operate!(dom, DOMOperation.SETTEXT, element, string(observable[]))
        push!(current_scope(dom).observers, on(value -> operate!(dom, DOMOperation.SETTEXT, element, string(value)), observable))
    end
    push!(get!(Vector{Any}, dom.bindings, set.node), bind)
    return nothing
end

"""
Call the listener `listener` with what the page sent along (`nothing` for nothing). A
listener of what was taken away since is not called.
"""
function event!(dom::WasmDOM, listener::UInt32, value::Union{Nothing,String})
    callback = get(dom.listeners, listener, nothing)
    callback === nothing || callback.f(value)
    flush!(dom)
    handled!(dom.collector)
    return nothing
end

"Show the DOM of `app` on the page in place of its still copy."
function mount!(session::Session, app::App)
    dom = page_dom(session)
    root = shown!(session, dom, rendered_dom(session, app))::Int32
    operate!(dom, DOMOperation.MOUNT, root)
    flush!(dom)
    return nothing
end

"""
    serve_workload(app::App, ::MainThread, js)

Serve `app` as a session on the page's own thread serves it ([`serve`](@ref) with the
page's functions `js`, which in ordinary Julia do nothing and return 0) and fire its event
handlers: every one there is when it is shown, and after each of those, one of each new
kind of handler that firing it brought (one row's, of a list that got rows). An event
arrives as the page sends it, as a message, and takes the way of one through the session.
What Julia compiles for that is what a build of a page compiles into its module (Whisk).
A handler that fails is reported (`serve`) and the others are fired still.
"""
function serve_workload(app::App, runner::MainThread, js; precompile_workload = nothing)
    messages = Channel{Vector{UInt8}}(Inf)
    host = OfflineWasmHost(messages, js)
    played = Channel{Task}(1)
    serve(app, host; runner) do session
        try
            play!(page_dom(session), messages)
            precompile_workload === nothing || precompile_workload(session)
        finally
            put!(played, current_task())
            close(messages)
        end
    end
    fetch(take!(played))
    return nothing
end

function play!(dom::WasmDOM, messages::Channel{Vector{UInt8}})
    initial = sort!(collect(keys(dom.listeners)))
    kinds = Set{Any}()
    for listener in initial
        fire!(dom, messages, listener)
        for other in sort!(collect(keys(dom.listeners)))
            other in initial && continue
            callback = get(dom.listeners, other, nothing)
            callback === nothing && continue
            kind = typeof(callback.f)
            kind in kinds && continue
            push!(kinds, kind)
            fire!(dom, messages, other)
        end
    end
    return nothing
end

"The message of the page for the event of `listener`, the event telling `value` (`nothing`: nothing)."
event_message(listener::UInt32, value::Union{Nothing,String}) =
    UInt8[UInt8('E'); reinterpret(UInt8, [htol(listener)]); value === nothing ? UInt8[] : codeunits(value)]

"Send the event of `listener` to the session as the page does, and wait until it was handled."
function fire!(dom::WasmDOM, messages::Channel{Vector{UInt8}}, listener::UInt32)
    callback = get(dom.listeners, listener, nothing)
    callback === nothing && return nothing
    # (something of what the page can send for the listener, `what`)
    put!(messages, event_message(listener, (nothing, "1", "true", "0", "")[callback.what + 1]))
    # The session handles the page's events in order: once an event of its own was
    # handled, so was this one. (It comes with a value, as an input's event does.)
    done = Channel{Nothing}(1)
    probe = dom.next_listener += one(UInt32)
    dom.listeners[probe] = PageListener(1, false, _ -> put!(done, nothing))
    put!(messages, event_message(probe, "handled"))
    take!(done)
    delete!(dom.listeners, probe)
    return nothing
end
