# A child reference owns its rendered subtree. Insert and move place it after
# another child (nothing means first). Remove also releases its bindings.
# Browser references identify a mount even while rendered content is in flight.
struct BrowserChild{N}
    parent::N
    id::String
end

child_type(::N) where {N <: Node} = BrowserChild{N}

child_id(child::BrowserChild) = child.id
child_id(::Nothing) = nothing

function insert_child!(session::Session, parent::Node, after, value)
    child = BrowserChild(parent, string(uuid4()))
    id = child.id
    evaljs(session, js"""Bonito.Sessions.dom_children($(parent))?.insert($id, $(child_id(after)))""")
    try
        dom_in_js(session, value, js"elem => Bonito.Sessions.mount_dom_child($(parent), $id, elem)")
    catch
        remove_child!(session, child)
        rethrow()
    end
    return child
end

function move_child!(session::Session, child::BrowserChild, after)
    evaljs(session, js"""Bonito.Sessions.dom_children($(child.parent))?.move($(child.id), $(child_id(after)))""")
    return nothing
end

function remove_child!(session::Session, child::BrowserChild)
    evaljs(session, js"""Bonito.Sessions.dom_children($(child.parent))?.remove($(child.id))""")
    return nothing
end

# Own a listener for the lifetime of the rendered parent.
on_dom(f, session::Session, ::Node, observable::Observable) = on(f, session, observable)
