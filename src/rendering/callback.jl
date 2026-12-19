"""
What the page does when something happens there (a DOM event, a change of an
observable), described in Julia instead of written in JavaScript, so that it runs where
the page's code runs: each frontend compiles it ([`compile_js_callback`](@ref)), to
JavaScript for Bonito's JavaScript in a browser, and to Julia where Julia itself is in
the page ([`MainThread`](@ref)).

A JS callback is the value of an event attribute (`onclick = Notify(clicked, true)`) or
what `onjs` runs when an observable changes (`onjs(session, text, SetText(node))`).
"""
abstract type JSCallback end

"""
    Callback(f; js = nothing)

What a DOM event of an element does, as a Julia function: `DOM.button("Run"; onclick =
Callback(value -> run!(table)))`. `f` gets the value of the event's target where it has
one (the text of an input), as a `String`, and `nothing` otherwise.

Where Julia runs in the page as WebAssembly ([`WasmConnection`](@ref)), the event calls
`f` with nothing in between. Where Julia runs elsewhere, the event is sent to it and `f`
called there, a round trip; `js`, JavaScript taking the event, runs in the browser
instead, for what the browser can do on its own.
"""
struct Callback{F} <: JSCallback
    f::F
    js::Union{Nothing,JSCode}
end
Callback(f; js::Union{Nothing,JSCode} = nothing) = Callback(f, js)

"""
What a DOM event tells of its target, for [`Notify`](@ref): its `value` (`TargetValue`),
whether it is `checked` (`TargetChecked`), its value as a number (`TargetNumber`), the
position of the option chosen, from 1 (`TargetIndex`), the URLs of the files chosen
(`TargetFiles`).
"""
abstract type EventValue end
struct TargetValue <: EventValue end
struct TargetChecked <: EventValue end
struct TargetNumber <: EventValue end
struct TargetIndex <: EventValue end
struct TargetFiles <: EventValue end

"""
    Notify(observable, value; only_changed = false, stop_propagation = false)

A DOM event sets `observable` to `value`: a value of its own, or what the event tells of
its target (an [`EventValue`](@ref): `Notify(text, TargetValue())`). `only_changed`: not
when the observable has the value already. `stop_propagation`: the event goes no further.
"""
struct Notify{T,V} <: JSCallback
    observable::Observable{T}
    value::V
    only_changed::Bool
    stop_propagation::Bool
end
Notify(observable::Observable, value; only_changed::Bool = false, stop_propagation::Bool = false) =
    Notify(observable, value, only_changed, stop_propagation)

"A DOM event goes no further (`stopPropagation`), and does nothing else."
struct StopPropagation <: JSCallback end

"""
    SetText(node)

The text of `node` is the value of an observable: `onjs(session, label, SetText(node))`.
"""
struct SetText <: JSCallback
    node::Hyperscript.Node
end

"""
What runs the page's side of `session`, which is what a [`JSCallback`](@ref) is compiled
for: its connection, and for Julia that runs in the page, where it runs
([`WasmRunner`](@ref)).
"""
frontend(session::Session) = frontend(connection(session))
frontend(connection::FrontendConnection) = connection
frontend(connection::WasmConnection) = connection.runner

"Where a page runs Bonito's JavaScript, which a JS callback is compiled to."
const JSFrontend = Union{FrontendConnection,WebWorker}

"""
    compile_js_callback(session, callback)
    compile_js_callback(frontend, session, callback)

What the frontend of `session` ([`frontend`](@ref)) runs for `callback`, a
[`JSCallback`](@ref) or `JSCode`: for a browser with Bonito's JavaScript, `JSCode`; for
Julia that builds the page's DOM itself ([`MainThread`](@ref)), what Julia runs, a
`PageListener` for an event.
"""
compile_js_callback(session::Session, callback) = compile_js_callback(frontend(session), session, callback)

compile_js_callback(::JSFrontend, ::Session, code::JSCode) = code

function compile_js_callback(::JSFrontend, session::Session, callback::Callback)
    callback.js === nothing || return callback.js
    event = Observable{Any}(nothing)
    on(value -> callback.f(value), session, event)
    return js"event => $(event).notify(event.target?.value ?? null)"
end

"The JavaScript of what an event tells of its target ([`EventValue`](@ref))."
event_value(::TargetValue) = js"(event.target ?? event.srcElement).value"
event_value(::TargetChecked) = js"(event.target ?? event.srcElement).checked"
event_value(::TargetNumber) = js"parseFloat((event.target ?? event.srcElement).value)"
event_value(::TargetIndex) = js"event.target.selectedIndex + 1"
event_value(::TargetFiles) = js"Array.from(event.target.files ?? [], (file) => URL.createObjectURL(file))"
event_value(value) = js"$(value)"

function compile_js_callback(::JSFrontend, ::Session, notify::Notify)
    stop = notify.stop_propagation ? js"event.stopPropagation();" : js""
    observable = notify.observable
    value = event_value(notify.value)
    notify.only_changed && return js"event => { $(stop) const value = $(value); if ($(observable).value != value) { $(observable).notify(value); } }"
    return js"event => { $(stop) $(observable).notify($(value)); }"
end

compile_js_callback(::JSFrontend, ::Session, ::StopPropagation) = js"event => event.stopPropagation()"

compile_js_callback(::JSFrontend, ::Session, set::SetText) = js"text => { $(set.node).innerText = text; }"

# An event attribute: what the browser runs for it
attribute_render(session::Session, parent, attribute::String, callback::JSCallback) =
    attribute_render(session, parent, attribute, compile_js_callback(session, callback))

"""
    onjs(session::Session, obs::Observable, callback::JSCallback)

Run `callback` ([`JSCallback`](@ref)) with the value of `obs` whenever it changes, where
the page's code runs.
"""
onjs(session::Session, obs::Observable, callback::JSCallback) =
    bind_callback!(dom_renderer(connection(session)), session, obs, callback)

bind_callback!(renderer, session::Session, obs::Observable, callback::JSCallback) =
    onjs(session, obs, compile_js_callback(session, callback))

"""
    bind_select!(session, node, labels, selected_index)

Keep a `<select>` in sync with its option labels and one-based selected index.
Browser selection changes update the index alongside any caller-supplied `onchange`.
"""
function bind_select!(session::Session, node::Hyperscript.Node, labels::Observable, selected_index::Observable)
    renderer = dom_renderer(connection(session))
    onchange = compile_js_callback(session, Notify(selected_index, TargetIndex()))
    return bind_select!(renderer, session, node, labels, selected_index, onchange)
end

function bind_select!(::Nothing, session::Session, node::Hyperscript.Node, options::Observable, index::Observable, onchange::JSCode)
    onload(session, node, js"""
        element => {
            element.addEventListener("change", $(onchange));
            const index = $(index);
            const setIndex = selected => {
                if (element.selectedIndex !== selected - 1) element.selectedIndex = selected - 1;
            };
            setIndex(index.value);
            index.on(setIndex);
            $(options).on(labels => {
                element.options.length = 0;
                labels.forEach((label, i) => element.options.add(new Option(label, i)));
                if (index.value !== 1) index.notify(1);
            });
        }
    """)
end
