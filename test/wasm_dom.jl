# A WebAssembly session on the page's own thread (`serve` with a host that has `js`):
# Bonito builds the page's DOM by calling the page's functions. Here they are stand-ins in
# Julia that build a DOM of `MockNode`s, and DOM events are posted to the session the way
# js_dependencies/WasmDOM.js posts them.
using Bonito, Test
using Bonito: Observable

mutable struct MockNode
    tag::String                 # "#text" for a text node
    text::String
    attributes::Dict{String,String}
    children::Vector{MockNode}
    parent::Union{Nothing,MockNode}
    listeners::Dict{String,UInt32}
end
MockNode(tag, text = "") = MockNode(tag, text, Dict{String,String}(), MockNode[], nothing, Dict{String,UInt32}())

textof(node::MockNode) = node.tag == "#text" ? node.text : join(textof.(node.children))

function detach!(node::MockNode)
    node.parent === nothing && return
    filter!(child -> child !== node, node.parent.children)
    node.parent = nothing
end

"The page's DOM functions (js_dependencies/WasmDOM.js) over `MockNode`s, and what they show."
mutable struct MockPage <: Bonito.WasmHost
    nodes::Vector{Union{Nothing,MockNode}}
    body::MockNode
    messages::Channel{Vector{UInt8}}
    styles::Vector{String}  # the CSS rules the page got
end
MockPage() = MockPage(Union{Nothing,MockNode}[], MockNode("body"), Channel{Vector{UInt8}}(Inf), String[])

function Base.insert!(page::MockPage, parent::MockNode, node::MockNode, at::Int)
    # insertBefore is a no-op when the child already occupies the requested position.
    if node.parent === parent
        previous = findfirst(child -> child === node, parent.children)
        previous < at && (at -= 1)
    end
    detach!(node)
    node.parent = parent
    insert!(parent.children, at, node)
end

function Base.setindex!(page::MockPage, node::Union{Nothing,MockNode}, handle::Int)
    handle > length(page.nodes) && append!(page.nodes, fill(nothing, handle - length(page.nodes)))
    page.nodes[handle] = node
end

"""
The page's function `apply`: carry out the operations Julia wrote down (as
js_dependencies/WasmDOM.js does), their text read from where it is in Julia's memory.
"""
function apply!(page::MockPage, operations::Vector{Float64})
    i = 1
    number() = (i += 1; operations[i - 1])
    text() = (address = UInt(number()); unsafe_string(Ptr{UInt8}(address), Int(number())))
    node(h) = page.nodes[Int(h)]
    Op = Bonito.DOMOperation
    while i <= length(operations)
        operation = Op.Operation(Int32(number()))
        h = Int(number())
        if operation == Op.ELEMENT
            page[h] = MockNode(text())
        elseif operation == Op.TEXTNODE
            page[h] = MockNode("#text", text())
        elseif operation == Op.SETTEXT
            n = node(h)
            n.tag == "#text" ? (n.text = text()) : (n.children = [MockNode("#text", text())])
        elseif operation in (Op.SETATTRIBUTE, Op.SETPROPERTY)
            name = text()
            node(h).attributes[name] = text()
        elseif operation == Op.SETFLAG
            name = text()
            number() != 0 ? (node(h).attributes[name] = "") : delete!(node(h).attributes, name)
        elseif operation == Op.APPEND
            parent = node(h)
            insert!(page, parent, node(number()), length(parent.children) + 1)
        elseif operation == Op.INSERTAFTER
            parent, child, after = node(h), node(number()), Int(number())
            insert!(page, parent, child, after == 0 ? 1 : findfirst(x -> x === node(after), parent.children) + 1)
        elseif operation == Op.REMOVE
            detach!(node(h))
        elseif operation == Op.CLEAR
            foreach(c -> c.parent = nothing, node(h).children)
            empty!(node(h).children)
        elseif operation == Op.RELEASE
            foreach(_ -> page[Int(number())] = nothing, 1:h)
        elseif operation == Op.LISTEN
            name = text()
            node(h).listeners[name] = UInt32(number())
            number(); number()  # what the listener sends, whether it stops the event
        elseif operation == Op.STYLE
            push!(page.styles, text())
        elseif operation == Op.ADDCLASS
            n = node(h)
            n.attributes["class"] = strip(get(n.attributes, "class", "") * " " * text())
        elseif operation == Op.MOUNT
            empty!(page.body.children)
            push!(page.body.children, node(h))
            node(h).parent = page.body
        end
    end
    return 0.0
end

Bonito.send(::MockPage, ::Vector{UInt8}) = nothing
Bonito.messages(page::MockPage) = page.messages
Bonito.publish_asset(::MockPage, ::Vector{UInt8}, ::String) = "about:blank"
Bonito.js_function(page::MockPage, name::String) =
    name == "apply" ? operations -> apply!(page, operations) : nothing

"Post the DOM event `name` of `node` to the session, as the page does."
event!(page::MockPage, node::MockNode, name::String, value = nothing) =
    put!(page.messages, Bonito.event_message(node.listeners[name], value))

function find(f, node::MockNode)
    f(node) && return node
    for child in node.children
        found = find(f, child)
        found === nothing || return found
    end
    return nothing
end
byid(page::MockPage, id) = find(n -> get(n.attributes, "id", nothing) == id, page.body)

"Wait until `condition()` holds; Julia handles the events in tasks of its own."
function eventually(condition; timeout = 5)
    t0 = time()
    while !condition()
        time() - t0 > timeout && return false
        sleep(0.01)
    end
    return true
end

@testset "WebAssembly session on the page's thread" begin
    page = MockPage()
    count = Observable(0)
    rows = Observable([1, 2, 3])
    struct MockRow
        id::Int
        label::Observable{String}
    end
    labels = Dict(i => MockRow(i, Observable("row $i")) for i in 1:5)
    Bonito.jsrender(session::Bonito.Session, row::MockRow) =
        Bonito.jsrender(session, DOM.tr(DOM.td(string(row.id)), DOM.td(row.label)))
    items = map(ids -> [labels[i] for i in ids], rows)
    clicked = Ref{Any}(:none)
    app = App() do session
        DOM.div(
            DOM.button("more"; id = "more", onclick = Callback(_ -> count[] += 1)),
            DOM.span(count; id = "count", class = map(c -> isodd(c) ? "odd" : "even", count)),
            DOM.input(; id = "name", oninput = Callback(value -> clicked[] = value)),
            Bonito.Button("Run"; style = nothing, id = "run"),
            DOM.table(KeyedList(items; key = row -> row.id, container = DOM.tbody(; id = "tbody"))))
    end
    served = @async Bonito.serve(app, page; runner = Bonito.MainThread())
    @test eventually(() -> byid(page, "tbody") !== nothing)
    tbody = byid(page, "tbody")
    ids() = [textof(row.children[1]) for row in tbody.children]
    @test ids() == ["1", "2", "3"]
    @test textof(byid(page, "count")) == "0"

    event!(page, byid(page, "more"), "click")
    @test eventually(() -> textof(byid(page, "count")) == "1")
    @test byid(page, "count").attributes["class"] == "odd"
    event!(page, byid(page, "name"), "input", "Ada")
    @test eventually(() -> clicked[] == "Ada")

    # keyed: a row that stays keeps its node. (What changes outside an event reaches the
    # page once Julia's other tasks ran: `eventually`.)
    second = tbody.children[2]
    rows[] = [3, 2, 1, 4]
    @test eventually(() -> ids() == ["3", "2", "1", "4"])
    @test tbody.children[2] === second
    rows[] = [1, 4, 3, 2]
    @test eventually(() -> ids() == ["1", "4", "3", "2"])
    @test tbody.children[4] === second
    # Insert after a survivor that also moves in the same update.
    rows[] = [4, 5, 2, 1]
    @test eventually(() -> ids() == ["4", "5", "2", "1"])
    @test tbody.children[3] === second
    rows[] = [4, 2]
    @test eventually(() -> ids() == ["4", "2"])
    @test tbody.children[2] === second
    labels[2].label[] = "changed"
    @test eventually(() -> textof(second.children[2]) == "changed")
    # a row that went is let go of: its label no longer reaches the page, its nodes are released
    @test isempty(Bonito.Observables.listeners(labels[1].label))
    @test Base.count(!isnothing, page.nodes) < 30

    rows[] = Int[]
    @test eventually(() -> isempty(tbody.children))
    rows[] = [5, 3]
    @test eventually(() -> ids() == ["5", "3"])
    # several changes before Julia waits reach the page in one batch, in order
    rows[] = [1]; rows[] = [2, 1]; labels[1].label[] = "last"
    @test eventually(() -> ids() == ["2", "1"] && textof(tbody.children[2].children[2]) == "last")
    close(page.messages)
    wait(served)
end

@testset "Bonito's widgets on the page's thread" begin
    page = MockPage()
    button = Bonito.Button("Go"; id = "go")
    textfield = Bonito.TextField("a"; id = "text")
    checkbox = Bonito.Checkbox(false; id = "check")
    slider = Bonito.Slider(1:10; id = "slide")
    app = App(() -> DOM.div(button, textfield, checkbox, slider))
    served = @async Bonito.serve(app, page; runner = Bonito.MainThread())
    @test eventually(() -> byid(page, "slide") !== nothing)
    @test textof(byid(page, "go")) == "Go"
    event!(page, byid(page, "go"), "click")
    @test eventually(() -> button.value[] == true)
    # what the button says changes with its content (a typed `onjs`, bound to its element)
    button.content[] = "Again"
    @test eventually(() -> textof(byid(page, "go")) == "Again")
    event!(page, byid(page, "text"), "change", "typed")
    @test eventually(() -> textfield.value[] == "typed")
    event!(page, byid(page, "check"), "change", "true")
    @test eventually(() -> checkbox.value[] == true)
    event!(page, byid(page, "slide"), "input", "4")
    @test eventually(() -> slider.value[] == 4)
    # the widgets' styles are classes, whose rules the page got once each
    @test !isempty(page.styles) && allunique(page.styles)
    @test occursin("bs-", byid(page, "go").attributes["class"])
    close(page.messages)
    wait(served)
end

@testset "Wasm export workload runs after recorded widget interactions" begin
    for runner in (Bonito.WebWorker(), Bonito.MainThread())
        calls = Symbol[]
        recorded_runner = Ref{Any}(nothing)
        app = App() do session
            button = Button("Record")
            on(session, button.value) do clicked
                clicked && push!(calls, :widget)
            end
            Bonito.record_states(session, DOM.div(button))
        end
        hook = session -> begin
            recorded_runner[] = Bonito.connection(session).runner
            push!(calls, :extra)
        end
        Bonito.serve_workload(app, runner, _ -> Returns(0.0); precompile_workload = hook)
        @test recorded_runner[] === runner
        @test calls == [:widget, :extra]
    end
end
