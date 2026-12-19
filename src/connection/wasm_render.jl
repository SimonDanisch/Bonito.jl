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
    attributes = Hyperscript.attrs(node)
    element = element!(dom, Hyperscript.tag(node), get(attributes, "juliasvgnode", false) === true)
    for (name, value) in attributes
        name == "juliasvgnode" && continue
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

struct PageChild
    node::Int32
    owner::WasmScope
    scope::WasmScope
end

child_type(::PageNode) = PageChild
child_handle(child::PageChild) = child.node
child_handle(::Nothing) = Int32(0)

function on_dom(f, session::Session, ::PageNode, observable::Observable)
    dom = page_dom(session)
    scope = current_scope(dom)
    observer = on(value -> within(() -> f(value), dom, scope), observable)
    push!(scope.observers, observer)
    return observer
end

function update_children!(session::Session, parent::PageNode, removed, moved)
    dom = page_dom(session)
    for child in removed
        remove_child!(dom, child.node)
        delete!(child.owner.children, child.scope)
        release!(dom, child.scope)
    end
    for (child, after) in moved
        insert_child!(dom, parent.handle, child.node, child_handle(after))
    end
    return nothing
end

reserve_children!(::Session, ::PageNode, inserts, mounted) = nothing
child_reservation(::Nothing, index) = nothing
cancel_child_reservations!(::Session, ::PageNode, ::Nothing, index) = nothing

function insert_child!(session::Session, parent::PageNode, after, value, ::Nothing)
    dom = page_dom(session)
    owner = current_scope(dom)
    scope = child_scope!(owner)
    node = try
        within(dom, scope) do
            child = shown!(session, dom, value)::Int32
            return child == 0 ? textnode!(dom, "") : child
        end
    catch
        delete!(owner.children, scope)
        release!(dom, scope)
        rethrow()
    end
    insert_child!(dom, parent.handle, node, child_handle(after))
    return PageChild(node, owner, scope)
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
function attribute!(::Session, dom::WasmDOM, element::Int32, name::String, value::Bool)
    if is_boolean_attribute(name)
        return operate!(dom, DOMOperation.SETFLAG, element, name, value)
    end
    return operate!(dom, DOMOperation.SETATTRIBUTE, element, name, string(value))
end
attribute!(::Session, ::WasmDOM, ::Int32, ::String, ::Nothing) = nothing
attribute!(session::Session, dom::WasmDOM, element::Int32, name::String, asset::AbstractAsset) =
    operate!(dom, DOMOperation.SETATTRIBUTE, element, name, url(session, asset))

function attribute!(session::Session, dom::WasmDOM, element::Int32, name::String, observable::Observable)
    # An HTML attribute seeds the default checked state. Later writes change
    # the live property, including after the user has interacted with the input.
    if name == "checked"
        attribute!(session, dom, element, name, observable[])
        set(value::Union{Nothing,Bool}) = operate!(dom, DOMOperation.SETBOOLPROPERTY, element, name, value === true)
        set(value) = operate!(dom, DOMOperation.SETPROPERTY, element, name, string(value))
        push!(current_scope(dom).observers, on(set, observable))
    else
        set_value(value) = if name in ("value", "selectedIndex") && !(value isa Bool)
            operate!(dom, DOMOperation.SETPROPERTY, element, name, value === nothing ? "" : string(value))
        elseif value === nothing
            operate!(dom, DOMOperation.REMOVEATTRIBUTE, element, name)
        else
            attribute!(session, dom, element, name, value)
        end
        initial = observable[]
        initial === nothing || set_value(initial)
        push!(current_scope(dom).observers, on(set_value, observable))
    end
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

function bind_select!(dom::WasmDOM, session::Session, node::Node, options::Observable, index::Observable, change::JSCallback)
    onchange = compile_js_callback(session, change)
    bind = function (element)
        listen!(dom, element, "change", onchange)
        scope = current_scope(dom)
        push!(scope.observers, on(index) do selected
            operate!(dom, DOMOperation.SETPROPERTY, element, "selectedIndex", string(selected - 1))
        end)
        push!(scope.observers, on(options) do labels
            operate!(dom, DOMOperation.SETOPTIONS, element, length(labels))
            for label in labels
                operands!(dom, label)
            end
            index[] == 1 || (index[] = 1)
        end)
    end
    push!(get!(Vector{Any}, dom.bindings, node), bind)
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
