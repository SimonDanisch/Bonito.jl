# Fine-grained list of widgets with stable per-item identity. Diffs an
# `Observable{Vector{T}}` against the previously shipped key list and
# emits the minimum DOM ops (insert/remove/move). Survivors keep their
# JS-side bindings; no remount.

const KeyedListLib = ES6Module(
    joinpath(@__DIR__, "..", "..", "js_dependencies", "KeyedList.js"))

# (`F`, the type of the key function: the key of each item is a call, not a dispatch)
mutable struct KeyedList{T,F}
    items :: Observable{Vector{T}}
    keyfn :: F
    container :: Hyperscript.Node{Hyperscript.HTMLSVG}
end

"""
    KeyedList(items::Observable{Vector{T}}; key = hash, container = DOM.div(...)) -> KeyedList

`T` must have a `Bonito.jsrender(::Session, ::T)` method. `key(item)`
derives the stable identity used for diffing. Default `hash` works for
widgets held by stable instance across rebuilds (cache them in a Dict
keyed by their natural id and re-emit the same instances each render).

The items are the children of `container`, by default a `display: contents`
div. Items whose parent the markup fixes need it as the container, e.g. table
rows: `KeyedList(rows; container = DOM.tbody())`.
"""
function KeyedList(items::Observable{Vector{T}};
                    key::Function = hash,
                    container = DOM.div(; class = "bonito-keyed-list",
                                          style = Styles("display" => "contents"))) where {T}
    hasmethod(jsrender, Tuple{Session, T}) ||
        error("KeyedList items must have a Bonito.jsrender(session, ::$T) method")
    KeyedList{T,typeof(key)}(items, key, container)
end

# Move surviving children into their final relative order before inserting new ones.
# Each insert can then refer to its actual predecessor, including another new child.
function diff_keyed_list(old_keys::Vector{String}, new_keys::Vector{String})
    new_set = Set(new_keys)
    old_positions = Dict(key => i for (i, key) in enumerate(old_keys))
    removes = [key for key in old_keys if key ∉ new_set]
    inserts = Tuple{String,Union{String,Nothing},Int}[]
    survivors = String[]
    positions = Int[]
    previous = nothing
    for (i, key) in enumerate(new_keys)
        position = get(old_positions, key, 0)
        if position == 0
            push!(inserts, (key, previous, i))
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

function jsrender(session::Session, list::KeyedList)
    container, target = keyed_container(dom_renderer(connection(session)), session, list.container)
    old_keys = String[]
    function update!(items)
        keys = String[string(list.keyfn(item)) for item in items]
        change = diff_keyed_list(old_keys, keys)
        for key in change.removes
            remove_child!(target, key)
        end
        for (key, after) in change.moves
            move_child!(target, key, after)
        end
        finish_keyed_update!(target)
        for (key, after, index) in change.inserts
            insert_child!(target, key, after, items[index])
        end
        old_keys = keys
        return nothing
    end
    bind_keyed_items!(target, list.items, update!)
    return container
end

struct JSKeyedChildren
    session::Session
    container::Node
    operations::Observable{Vector{Any}}
    pending::Vector{Any}
end

function keyed_container(::Nothing, session::Session, container::Node)
    operations = Observable(Any[])
    evaljs(session, js"""
        const container = $(container);
        const pending = [];
        container.bonitoKeyedList = {
            pending,
            insertItem(...args) { pending.push(list => list.insertItem(...args)); },
            applyBatch(batch) { pending.push(list => list.applyBatch(batch)); },
        };
        $(operations).on(batch => container.bonitoKeyedList.applyBatch(batch));
        $(KeyedListLib).then(lib => lib.attach(container));
    """)
    return jsrender(session, container), JSKeyedChildren(session, container, operations, Any[])
end

bind_keyed_items!(children::JSKeyedChildren, items, update!) =
    on(update!, children.session, items; update=true)

remove_child!(children::JSKeyedChildren, key) =
    push!(children.pending, Dict{String,Any}("type" => "remove", "key" => key))
move_child!(children::JSKeyedChildren, key, after) =
    push!(children.pending, Dict{String,Any}("type" => "move", "key" => key, "after_key" => after))
function finish_keyed_update!(children::JSKeyedChildren)
    isempty(children.pending) || (children.operations[] = copy(children.pending))
    empty!(children.pending)
    return nothing
end
insert_child!(children::JSKeyedChildren, key, after, widget) =
    ship_keyed_insert!(children.session, children.container, key, after, widget)

function ship_keyed_insert!(session::Session,
                             container,
                             key::String,
                             after_key::Union{String,Nothing},
                             widget)
    dom_in_js(session, widget, js"""(elem) => {
        const c = $(container);
        if (c && c.bonitoKeyedList) {
            c.bonitoKeyedList.insertItem($(key), $(after_key), elem);
        }
    }""")
    return nothing
end
