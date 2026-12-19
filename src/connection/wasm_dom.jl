# The DOM of a session whose Julia runs on the page's own thread as WebAssembly
# (`MainThread`): Julia builds it itself and hands the page what it did in batches, which
# js_dependencies/WasmDOM.js carries out. No HTML, no JavaScript observables: the
# observables are Julia's, and what they show is set when they change. The one way back is
# a DOM event, which arrives as a message (`serve`). How the app is rendered into it is in
# wasm_render.jl.

"Bonito's DOM functions for the page (`js_dependencies/WasmDOM.js`), which the page gives Julia."
const WasmDOMLib = ES6Module(joinpath(@__DIR__, "..", "..", "js_dependencies", "WasmDOM.js"))

"""
    WasmScope()

What a part of the page holds while it is shown, to let go of when it goes: Julia's
listeners of observables, the page's event listeners, and the handles of its nodes.
"""
mutable struct WasmScope
    const observers::Vector{Observables.ObserverFunction}
    const listeners::Vector{UInt32}
    const handles::Vector{Int32}
    const children::Base.IdSet{WasmScope}
end
WasmScope() = WasmScope(Observables.ObserverFunction[], UInt32[], Int32[], Base.IdSet{WasmScope}())

function child_scope!(parent::WasmScope)
    scope = WasmScope()
    push!(parent.children, scope)
    return scope
end

"""
    IdleCollector(; idle = 0.5, limit = 256 * 2^20)

When the Julia of a page on the page's own thread collects its garbage fully: not while
the reader interacts, but once the page has been idle for `idle` seconds after an event,
or at once when the live heap grew by `limit` bytes since. After each full collection the
next one walks every object of the loaded images (Julia unmarks them in a full sweep:
`gc_sweep_sysimg`), which on a page with Bonito takes ~165 ms in WebAssembly, where the
rest of a collection takes ~10. So that walk follows the full collection at once, while
the page waits for nothing. Julia's own full collections are off meanwhile
(`jl_gc_enable_auto_full_collection`).
"""
mutable struct IdleCollector
    const idle::Float64
    const limit::Int
    timer::Union{Nothing,Timer}
    live::Int  # the live bytes after the last full collection
    automatic::Bool  # whether Julia collected fully by itself before
end
IdleCollector(; idle::Real = 0.5, limit::Integer = 256 * 2^20) =
    IdleCollector(Float64(idle), Int(limit), nothing, Base.gc_live_bytes(), true)

function start!(collector::IdleCollector)
    # The full-collection switch is available starting with Julia 1.12.
    @static if SERVES_WASM && VERSION >= v"1.12"
        collector.automatic = ccall(:jl_gc_enable_auto_full_collection, Cint, (Cint,), 0) != 0
    end
    return collector
end

function Base.close(collector::IdleCollector)
    collector.timer === nothing || close(collector.timer)
    collector.timer = nothing
    @static if SERVES_WASM && VERSION >= v"1.12"
        ccall(:jl_gc_enable_auto_full_collection, Cint, (Cint,), collector.automatic)
    end
    return nothing
end

"After an event: collect fully at once if the heap grew by the limit, else when the page is idle."
function handled!(collector::IdleCollector)
    (!SERVES_WASM || VERSION < v"1.12") && return nothing
    collector.timer === nothing || close(collector.timer)
    collector.timer = nothing
    if Base.gc_live_bytes() - collector.live > collector.limit
        collect!(collector)
    else
        collector.timer = Timer(_ -> collect!(collector), collector.idle)
    end
    return nothing
end

function collect!(collector::IdleCollector)
    collector.timer = nothing
    GC.gc(true)
    GC.gc(false)  # (the walk of the images that follows a full collection)
    collector.live = Base.gc_live_bytes()
    return nothing
end

# The operations on the page's DOM use the same numbers as js_dependencies/WasmDOM.js.
# Each operation number is followed by its operands. Text is sent as a byte address and length.
#
#   ELEMENT node tag          TEXTNODE node text
#   SETTEXT node text         SETATTRIBUTE node name value
#   SETFLAG node name on      SETPROPERTY node name value
#   APPEND parent node        INSERTAFTER parent node after (0: first)
#   REMOVE node               CLEAR node
#   RELEASE count nodes...    LISTEN node event listener what stop (see PageListener)
#   MOUNT node                STYLE 0 rules (CSS for the page's head)
#   ADDCLASS node class       SVG_ELEMENT node tag
#   SETBOOLPROPERTY node name on   REMOVEATTRIBUTE node name
#   SETOPTIONS node count labels...
module DOMOperation
@enum Operation::Int32 begin
    ELEMENT = 1
    TEXTNODE
    SETTEXT = 4
    SETATTRIBUTE
    SETFLAG
    SETPROPERTY
    APPEND
    INSERTAFTER
    REMOVE
    CLEAR
    RELEASE
    LISTEN
    MOUNT
    STYLE
    ADDCLASS
    SVG_ELEMENT
    SETBOOLPROPERTY
    REMOVEATTRIBUTE
    SETOPTIONS
end
end

"""
    PageListener(what, stop, f)

What a DOM event of an element does where Julia builds the page's DOM, which is what a
[`JSCallback`](@ref) compiles to there: the page sends what `what` says of the event's
target (0 nothing, 1 its `value`, 2 `checked`, 3 `selectedIndex`, 4 the object URLs of
its `files`, one per line), as text, and `f` gets it (`nothing` for nothing). `stop`: the
event goes no further (`stopPropagation`).
"""
struct PageListener
    what::Int32
    stop::Bool
    f::Any
end

"""
    WasmDOM(apply)

The page's DOM as Julia builds it, with the event listeners of what is shown. A node is a
handle, an `Int32` that Julia gives it and the page keeps it under (0: no node). What is
done to the DOM is written down (`operate!`) and handed to the page's function `apply`
(`js("apply")`, Whisk's `WhiskHost.JSFunction`) in one call: at the end of an event, of
mounting, and else when Julia next waits (`flush!`).

What is made goes into the scope that is current in the rendering task (see `within`), and is let go
of with it. `bindings` are what is to be done with the element of a node once it exists
(a typed `onjs` for a node not rendered yet); `styles` the classes whose CSS the page has.
"""
mutable struct WasmDOM
    const apply::Any  # (called once for a batch: a dispatch there costs nothing)
    const operations::Vector{Float64}
    const texts::Vector{String}  # what the operations' text points to, until the page has it
    const free::Vector{Int32}    # handles to give again
    next_handle::Int32
    flush_scheduled::Bool
    const listeners::Dict{UInt32,PageListener}
    next_listener::UInt32
    const scope::WasmScope  # what the page shows for as long as it is open
    const bindings::IdDict{Any,Vector{Any}}
    const styles::Set{String}
    const collector::IdleCollector
end

function WasmDOM(apply)
    scope = WasmScope()
    return WasmDOM(apply, Float64[], String[], Int32[], Int32(0), false, Dict{UInt32,PageListener}(), UInt32(0),
                   scope, IdDict{Any,Vector{Any}}(), Set{String}(), IdleCollector())
end

"The scope that what is made now goes into."
current_scope(dom::WasmDOM) = get(task_local_storage(), dom, dom.scope)::WasmScope

"`f()`, with what it makes going into `scope`."
within(f, dom::WasmDOM, scope::WasmScope) = task_local_storage(f, dom, scope)

operands!(::WasmDOM) = nothing
@inline function operands!(dom::WasmDOM, x::Real, rest...)
    push!(dom.operations, Float64(x))
    operands!(dom, rest...)
end
@inline function operands!(dom::WasmDOM, text::String, rest...)
    push!(dom.texts, text)
    push!(dom.operations, Float64(UInt(pointer(text))), Float64(sizeof(text)))
    operands!(dom, rest...)
end

"Write down the operation `operation` on the page's DOM, with its `operands`."
@inline function operate!(dom::WasmDOM, operation::DOMOperation.Operation, operands::Vararg{Union{Real,String},N}) where {N}
    dom.flush_scheduled || schedule_flush!(dom)
    push!(dom.operations, Float64(Integer(operation)))
    operands!(dom, operands...)
    return nothing
end

# What is done to the DOM outside an event (by a timer, a task of the app) reaches the
# page when Julia next waits: before that, every task that can run runs, this one too.
function schedule_flush!(dom::WasmDOM)
    dom.flush_scheduled = true
    schedule(Task(() -> flush!(dom)))
    return nothing
end

"Hand what was done to the DOM to the page, in one call."
function flush!(dom::WasmDOM)
    dom.flush_scheduled = false
    isempty(dom.operations) && return nothing
    GC.@preserve dom dom.apply(dom.operations)
    empty!(dom.operations)
    empty!(dom.texts)
    return nothing
end

function new_handle!(dom::WasmDOM)
    isempty(dom.free) || return pop!(dom.free)
    return dom.next_handle += one(Int32)
end

function element!(dom::WasmDOM, tag::String, svg::Bool)
    node = new_handle!(dom)
    operate!(dom, svg ? DOMOperation.SVG_ELEMENT : DOMOperation.ELEMENT, node, tag)
    push!(current_scope(dom).handles, node)
    return node
end

function textnode!(dom::WasmDOM, text::String)
    node = new_handle!(dom)
    operate!(dom, DOMOperation.TEXTNODE, node, text)
    push!(current_scope(dom).handles, node)
    return node
end

"Call `f(event value)` for the DOM event `event` of `element` (`listener`), for as long as the current scope lasts."
function listen!(dom::WasmDOM, element::Int32, event::String, listener::PageListener)
    id = dom.next_listener += one(UInt32)
    dom.listeners[id] = listener
    push!(current_scope(dom).listeners, id)
    operate!(dom, DOMOperation.LISTEN, element, event, id, listener.what, listener.stop)
    return nothing
end

"The page forgets the nodes `handles`, whose handles are given again."
function release!(dom::WasmDOM, handles::Vector{Int32})
    isempty(handles) && return nothing
    operate!(dom, DOMOperation.RELEASE, length(handles))
    append!(dom.operations, handles)
    append!(dom.free, handles)
    return nothing
end

"Let go of what `scope` holds: listeners stop, the page forgets the handles."
function release!(dom::WasmDOM, scope::WasmScope)
    forget!(dom, scope)
    foreach(child -> release!(dom, child), scope.children)
    empty!(scope.children)
    release!(dom, scope.handles)
    empty!(scope.handles)
    return nothing
end

# Julia's side of letting go: the listeners
function forget!(dom::WasmDOM, scope::WasmScope)
    foreach(off, scope.observers)
    foreach(listener -> delete!(dom.listeners, listener), scope.listeners)
    empty!(scope.observers); empty!(scope.listeners)
    return nothing
end
