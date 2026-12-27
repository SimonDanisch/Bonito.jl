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

# A rendered list is compiled in two parts. Its bookkeeping is the same for every list and
# compiled once: which children are mounted, what an update removes, moves and inserts,
# and the order in which updates are applied. Only what touches an item is compiled for
# the list's item type and key function (`item_keys`, `reconcile!`, `update!`), and it
# reaches the bookkeeping by static calls. The bookkeeping is `@noinline`, or it would be
# compiled into each list's part again.

# The children a rendered list shows, and the updates waiting to be applied.
mutable struct KeyedChildren{S<:Session,P,C}
    const session::S
    const parent::P
    const mounted::Dict{String,C}
    const pending::Vector{Any}
    keys::Vector{String}
    updating::Bool
end

# The children of a list in `container`, which is rendered here, without any yet.
@noinline function KeyedChildren(session::Session, container::Union{Nothing,Node})
    parent = jsrender(session, keyed_container(container))
    return KeyedChildren(session, parent, Dict{String,child_type(parent)}(), Any[], String[], false)
end

# The children an update has to render: `inserts[i]` shows the item at `sources[i]`.
struct KeyedInsertions{R}
    keys::Vector{String}
    inserts::Vector{Tuple{String,Union{String,Nothing}}}
    sources::Vector{Int}
    reservations::R
end

# Bring the mounted children to the order of `item_keys`, of which the first of each key
# counts. Returns what is left to render, or nothing if the list shows these keys already.
@noinline function place_survivors!(children::KeyedChildren, item_keys::Vector{String})
    item_keys == children.keys && return nothing
    keys = String[]
    sources = Dict{String,Int}()
    sizehint!(keys, length(item_keys))
    for (i, key) in enumerate(item_keys)
        haskey(sources, key) && continue
        sources[key] = i
        push!(keys, key)
    end
    keys == children.keys && return nothing
    (; session, parent, mounted) = children
    change = diff_keyed_list(children.keys, keys)
    if !isempty(change.removes) || !isempty(change.moves)
        removed = (mounted[key] for key in change.removes)
        moved = ((mounted[key], isnothing(after) ? nothing : mounted[after])
                 for (key, after) in change.moves)
        update_children!(session, parent, removed, moved)
    end
    for key in change.removes
        delete!(mounted, key)
    end
    reservations = reserve_children!(session, parent, change.inserts, mounted)
    return KeyedInsertions(keys, change.inserts, Int[sources[key] for (key, _) in change.inserts], reservations)
end

# The child that `inserts[i]` goes after, which can be one inserted just before it.
@noinline function child_before(children::KeyedChildren, insertions::KeyedInsertions, i::Int)
    after = last(insertions.inserts[i])
    return isnothing(after) ? nothing : children.mounted[after]
end

@noinline function mount_child!(children::KeyedChildren, insertions::KeyedInsertions, i::Int, child)
    children.mounted[first(insertions.inserts[i])] = child
    return nothing
end

# The surviving children are already ordered if rendering a new one fails.
@noinline function abandon_inserts!(children::KeyedChildren, insertions::KeyedInsertions, first_missing::Int)
    children.keys = filter!(key -> haskey(children.mounted, key), insertions.keys)
    cancel_child_reservations!(children.session, children.parent, insertions.reservations, first_missing)
    return nothing
end

# A child's renderer can yield or notify the list itself, so one update is applied at a
# time and what arrives meanwhile waits in `pending`. `:run`: the caller applies its
# update now. `:busy`: another is being applied and `queued` is nothing; the caller comes
# back with a copy of its items to queue. `:done`: queued, or the session is closed.
@noinline function start_update!(children::KeyedChildren, @nospecialize(queued))
    @lock deletion_lock(children.session) begin
        isclosed(children.session) && return :done
        if children.updating
            isnothing(queued) && return :busy
            push!(children.pending, queued)
            return :done
        end
        children.updating = true
        return :run
    end
end

# The update to apply next, or nothing: then the list is free for the next caller.
@noinline function next_update!(children::KeyedChildren)
    @lock deletion_lock(children.session) begin
        if isempty(children.pending) || isclosed(children.session)
            empty!(children.pending)
            children.updating = false
            return nothing
        end
        return popfirst!(children.pending)
    end
end

@noinline function stop_updates!(children::KeyedChildren)
    @lock deletion_lock(children.session) begin
        empty!(children.pending)
        children.updating = false
    end
    return nothing
end

function item_keys(keyfn::F, items::Vector{T}) where {F,T}
    keys = Vector{String}(undef, length(items))
    for i in eachindex(items)
        keys[i] = string(keyfn(items[i]))
    end
    return keys
end

function reconcile!(children::KeyedChildren, keyfn::F, items::Vector{T}) where {F,T}
    insertions = place_survivors!(children, item_keys(keyfn, items))
    isnothing(insertions) && return nothing
    rendered = 0
    try
        for i in eachindex(insertions.sources)
            child = insert_child!(children.session, children.parent, child_before(children, insertions, i),
                                  items[insertions.sources[i]], child_reservation(insertions.reservations, i))
            mount_child!(children, insertions, i, child)
            rendered = i
        end
    catch
        abandon_inserts!(children, insertions, rendered + 1)
        rethrow()
    end
    children.keys = insertions.keys
    return nothing
end

# Apply edits in order, without holding the session lock while running widget code.
function update!(children::KeyedChildren, keyfn::F, items::Vector{T}) where {F,T}
    state = start_update!(children, nothing)
    state === :busy && (state = start_update!(children, copy(items)))
    state === :run || return nothing
    try
        while true
            reconcile!(children, keyfn, items)
            next = next_update!(children)
            isnothing(next) && return nothing
            items = next::Vector{T}
        end
    catch
        stop_updates!(children)
        rethrow()
    end
end

function jsrender(session::Session, list::KeyedList)
    children = KeyedChildren(session, list.container)
    keyfn = list.keyfn
    on_dom(items -> update!(children, keyfn, items), session, children.parent, list.items)
    update!(children, keyfn, list.items[])
    return children.parent
end
