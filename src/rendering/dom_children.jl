# A child reference owns its rendered subtree. Inserts and moves place it after
# another child (nothing means first). Removing it also releases its bindings.
child_type(::Node) = Int

child_id(id::Int) = id
child_id(::Nothing) = 0

function insert_child!(session::Session, parent::Node, after, value)
    # A reservation keeps its identity until its content arrives. Never reuse
    # the ID, even when the same key is removed and immediately reinserted.
    id = Threads.atomic_add!(dom_uuid_counter(session), 1) + 1
    evaljs(session, js"""Bonito.Sessions.dom_children($(parent))?.insert($id, $(child_id(after)))""")
    try
        dom_in_js(session, value, js"elem => Bonito.Sessions.mount_dom_child($(parent), $id, elem)")
    catch
        evaljs(session, js"""Bonito.Sessions.dom_children($(parent))?.remove($id)""")
        rethrow()
    end
    return id
end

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
