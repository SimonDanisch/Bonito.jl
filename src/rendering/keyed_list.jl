const KeyedListLib = ES6Module(
    joinpath(@__DIR__, "..", "..", "js_dependencies", "KeyedList.js"))

struct KeyedList{T,F,C}
    items::Observable{Vector{T}}
    keyfn::F
    container::C
end

"""
    KeyedList(items::Observable{Vector{T}}; key = hash, container = nothing) -> KeyedList

Render a list whose items have stable identity. `T` must have a
`Bonito.jsrender(::Session, ::T)` method. Items with unchanged keys keep their
DOM and bindings across updates. Pass a `container` when the markup requires a
particular parent, such as `DOM.tbody()` for table rows.
"""
function KeyedList(items::Observable{Vector{T}}; key::Function = hash, container::Union{Nothing,Node} = nothing) where {T}
    hasmethod(jsrender, Tuple{Session, T}) ||
        error("KeyedList items must have a Bonito.jsrender(session, ::$T) method")
    return KeyedList(items, key, container)
end

keyed_container(::Nothing) = DOM.div(; class = "bonito-keyed-list", style = Styles("display" => "contents"))
keyed_container(node::Node) = node

function jsrender(session::Session, list::KeyedList)
    return render_keyed_list(dom_renderer(connection(session)), session, list)
end

function render_keyed_list(::Nothing, session::Session, list::KeyedList{T}) where {T}
    layout = Observable((0, Int[]))
    tokens = Dict{String, Int}()
    container = keyed_container(list.container)

    evaljs(session, js"""
        const c = $(container);
        c.bonitoKeyedList = {
            pending: [],
            insertItem(token, elem) {
                this.pending.push({token, elem});
            },
        };
        $(KeyedListLib).then(lib => lib.attach(c, $(layout)));
    """)

    on(session, list.items; update = true) do items
        lock(deletion_lock(session)) do
            isclosed(session) && return nothing
            serial, previous = layout[]
            order = Int[]
            next_tokens = Dict{String, Int}()
            inserts = Tuple{Int, T}[]
            for item in items
                key = string(list.keyfn(item))
                haskey(next_tokens, key) && continue
                token = get(tokens, key, 0)
                if iszero(token)
                    serial += 1
                    token = serial
                    push!(inserts, (token, item))
                end
                next_tokens[key] = token
                push!(order, token)
            end
            previous == order && return nothing
            tokens = next_tokens
            # Send the complete layout. Rendering an inserted subsession can
            # finish after subsequent edits have already removed its token.
            layout[] = (serial, order)
            for (token, widget) in inserts
                dom_in_js(session, widget, js"""elem => {
                    $(container).bonitoKeyedList.insertItem($token, elem);
                }""")
            end
            return nothing
        end
    end

    return jsrender(session, container)
end
