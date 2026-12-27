# A child reference owns its rendered subtree. Inserts and moves place it after
# another child (nothing means first). Removing it also releases its bindings.
child_type(::Node) = Int

child_id(id::Int) = id
child_id(::Nothing) = 0

function reserve_children!(session::Session, parent::Node, inserts, mounted)
    isempty(inserts) && return Int[]
    # Reserve the positions together, before any child renderer can yield.
    # IDs remain unique even if a key is removed before its content arrives.
    ids = Vector{Int}(undef, length(inserts))
    predecessors = similar(ids)
    reserved = Dict{String,Int}()
    for (i, (key, after)) in enumerate(inserts)
        predecessors[i] = isnothing(after) ? 0 : get(() -> mounted[after], reserved, after)
        ids[i] = reserved[key] = Threads.atomic_add!(dom_uuid_counter(session), 1) + 1
    end
    evaljs(session, js"""Bonito.Sessions.dom_children($(parent))?.reserve($ids, $predecessors)""")
    return ids
end

child_reservation(ids::Vector{Int}, index) = ids[index]

function cancel_child_reservations!(session::Session, parent::Node, ids::Vector{Int}, first)
    first > length(ids) && return nothing
    return update_children!(session, parent, @view(ids[first:end]), ())
end

function insert_child!(session::Session, parent::Node, after, value, id::Int)
    dom_in_js(session, value, mount_child_js(parent, id))
    return id
end

@noinline mount_child_js(parent::Node, id::Int) = js"elem => Bonito.Sessions.mount_dom_child($(parent), $id, elem)"

function update_children!(session::Session, parent::Node, removed, moved)
    removals = collect(Int, removed)
    # Positive IDs move in order after the last child. A nonpositive ID
    # changes the predecessor (0 means first) and starts a new run.
    moves = Int[]
    sizehint!(moves, length(moved))
    previous = 0
    for (child, after) in moved
        predecessor = child_id(after)
        predecessor == previous || push!(moves, -predecessor)
        push!(moves, child)
        previous = child
    end
    evaljs(session, js"""Bonito.Sessions.dom_children($(parent))?.update($removals, $moves)""")
    return nothing
end

# Own a listener for the lifetime of the rendered parent.
on_dom(f, session::Session, ::Node, observable::Observable) = on(f, session, observable)
