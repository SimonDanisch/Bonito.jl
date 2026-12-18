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

function jsrender(session::Session, list::KeyedList{T}) where {T}
    parent = jsrender(session, keyed_container(list.container))
    mounted = Dict{String,child_type(parent)}()
    previous = Ref(String[])
    pending = Vector{T}[]
    updating = Ref(false)

    function reconcile(items)
        keys = String[]
        by_key = Dict{String,T}()
        for item in items
            key = string(list.keyfn(item))
            haskey(by_key, key) && continue
            by_key[key] = item
            push!(keys, key)
        end
        keys == previous[] && return nothing

        change = diff_keyed_list(previous[], keys)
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
        inserted = 0
        try
            for (i, (key, after)) in enumerate(change.inserts)
                predecessor = isnothing(after) ? nothing : mounted[after]
                mounted[key] = insert_child!(session, parent, predecessor, by_key[key], child_reservation(reservations, i))
                inserted = i
            end
        catch
            # The surviving children are already ordered if rendering a new one fails.
            previous[] = filter!(key -> haskey(mounted, key), keys)
            cancel_child_reservations!(session, parent, reservations, inserted + 1)
            rethrow()
        end
        previous[] = keys
        return nothing
    end

    function update(items)
        # A child's renderer can yield or notify the list itself. Apply edits in
        # order without holding the session lock while running widget code.
        @lock deletion_lock(session) begin
            isclosed(session) && return nothing
            if updating[]
                push!(pending, copy(items))
                return nothing
            end
            updating[] = true
        end
        try
            while true
                reconcile(items)
                @lock deletion_lock(session) begin
                    if isempty(pending) || isclosed(session)
                        empty!(pending)
                        updating[] = false
                        return nothing
                    end
                    items = popfirst!(pending)
                end
            end
        catch
            @lock deletion_lock(session) begin
                empty!(pending)
                updating[] = false
            end
            rethrow()
        end
    end

    on_dom(update, session, parent, list.items)
    update(list.items[])
    return parent
end
