# styleable_slider_app defined in test_helpers.jl

@testset "StylableSlider" begin
    testsession(styleable_slider_app; port=8555) do app
        dom = app.dom
        a = children(dom)[1]
        @test a.value[] == 1
        @test a.index[] == 1
        b = children(dom)[2]
        @test b.value[] == 2
        @test b.index[] == 2
        c = children(dom)[3]
        @test c.value[] == "b"
        @test c.index[] == 2
    end
end

@testset "Class with observable" begin
    app = App() do session
        class = Observable("no-test")
        evaljs(session, js"""
            $(class).notify("test");
        """)
        DOM.div(DOM.div("HEY HEY"; class=class))
    end
    display(edisplay, app)
    Bonito.wait_for_ready(app)
    success = Bonito.wait_for() do
        class = evaljs_value(app.session[], js"""(()=>{
            const b = document.querySelector(".test");
            if (!b) return "no class";
            return b.className;
        })()""")
        return class == "test"
    end
    @test success == :success
end

# Regression: `update_node_attribute` reached every attribute through its
# reflecting IDL PROPERTY (`node[attribute] = value`). That is required for
# `value`/`checked` — assigning the property is what moves the live state — but
# an attribute with no such property (`data-*`, `aria-*`, any hyphenated custom
# attribute) took the assignment on an EXPANDO instead, leaving the real
# attribute frozen at whatever the first render wrote. Silently: the expando is
# invisible to CSS selectors, to `element.dataset` and to `getAttribute`, and an
# Observable CHILD of the same node kept updating perfectly — so it presented as
# a styling bug, not a binding one.
@testset "data attribute with observable" begin
    app = App() do session
        state = Observable("before")
        evaljs(session, js"""
            $(state).notify("after");
        """)
        DOM.div(DOM.div("HEY HEY"; id="probe", dataState=state, title=state))
    end
    display(edisplay, app)
    Bonito.wait_for_ready(app)
    success = Bonito.wait_for() do
        res = evaljs_value(app.session[], js"""(()=>{
            const b = document.getElementById("probe");
            if (!b) return "no node";
            return JSON.stringify({
                attr: b.getAttribute("data-state"),
                dataset: b.dataset.state,
                title: b.getAttribute("title"),
                // the old code left the new value here instead
                expando: b["data-state"] ?? null,
            });
        })()""")
        res == """{"attr":"after","dataset":"after","title":"after","expando":null}"""
    end
    @test success == :success
end

@testset "boolean and string attributes" begin
    flag = Observable(false)
    app = App(() -> DOM.button("toggle"; id = "boolean-attributes",
        disabled = flag, ariaExpanded = flag, dataActive = flag))
    display(edisplay, app)
    session = app.session[]
    attributes() = evaljs_value(session, js"""(() => {
        const node = document.getElementById('boolean-attributes');
        return [node.disabled, node.getAttribute('aria-expanded'), node.dataset.active];
    })()""")
    @test attributes() == [false, "false", "false"]
    flag[] = true
    @test Bonito.wait_for(() -> attributes() == [true, "true", "true"]) == :success
    flag[] = false
    @test Bonito.wait_for(() -> attributes() == [false, "false", "false"]) == :success
end

@testset "Dropdown stays in sync as options change" begin
    dropdown = Dropdown(["First", "Second", "Third"]; index=2,
        onchange=js"event => { event.currentTarget.dataset.lastSelection = event.currentTarget.value; }")
    app = App(() -> dropdown)
    display(edisplay, app)
    Bonito.wait_for_ready(app)
    session = app.session[]
    selected() = evaljs_value(session, js"document.querySelector('select').selectedOptions[0].text")
    @test selected() == "Second"
    dropdown.option_index[] = 3
    @test Bonito.wait_for(() -> selected() == "Third") === :success
    dropdown.options[] = ["New first", "New second"]
    @test Bonito.wait_for(() -> dropdown.option_index[] == 1 && selected() == "New first") === :success
    @test evaljs_value(session, js"""(() => {
        const select = document.querySelector('select');
        select.selectedIndex = 1;
        select.dispatchEvent(new Event('change', { bubbles: true }));
        return select.dataset.lastSelection === select.value;
    })()""")
    @test Bonito.wait_for(() -> dropdown.option_index[] == 2 && dropdown.value[] == "New second") === :success
end

struct KeyedListTestRow
    id::String
    label::String
end

Bonito.jsrender(session::Session, row::KeyedListTestRow) =
    Bonito.jsrender(session, DOM.span(row.label; class = "keyed-list-test-row"))

@testset "KeyedList reserves a batch of insertions in one message" begin
    items = Observable(Int[])
    session = Session(Bonito.NoConnection(); asset_server=Bonito.NoServer())
    try
        Bonito.jsrender(session, Bonito.KeyedList(items; key=identity))
        empty!(session.message_queue)
        items[] = [1, 2, 3, 4]
        @test length(session.message_queue) == 5
    finally
        close(session)
    end
end

@testset "KeyedList ignores a delayed insertion after removing its key" begin
    items = Observable(KeyedListTestRow[])
    app = App(() -> DOM.div(Bonito.KeyedList(items; key = row -> row.id)))
    display(edisplay, app)
    Bonito.wait_for_ready(app)
    session = app.session[]
    attached = Bonito.wait_for() do
        evaljs_value(session, js"Boolean(document.querySelector('.bonito-keyed-list'))")
    end
    @test attached == :success
    evaljs_value(session, js"""(() => {
        const list = Bonito.Sessions.dom_children(document.querySelector('.bonito-keyed-list'));
        list.testInserts = [];
        list.testDeliver = list.mount.bind(list);
        list.mount = (...args) => list.testInserts.push(args);
        return true;
    })()""")
    function queued()
        evaljs_value(session, js"document.querySelector('.bonito-keyed-list').bonitoDOMChildren.testInserts.length")
    end
    items[] = [KeyedListTestRow("same", "stale")]
    @test Bonito.wait_for(() -> queued() == 1) == :success
    items[] = KeyedListTestRow[]
    items[] = [KeyedListTestRow("same", "current")]
    @test Bonito.wait_for(() -> queued() == 2) == :success
    rows = evaljs_value(session, js"""(() => {
        const container = document.querySelector('.bonito-keyed-list');
        const list = container.bonitoDOMChildren;
        for (const args of list.testInserts.reverse()) list.testDeliver(...args);
        list.mount = list.testDeliver;
        list.original = container.querySelector('.keyed-list-test-row');
        return [...document.querySelectorAll('.keyed-list-test-row')].map(row => row.textContent);
    })()""")
    @test rows == ["current"]
    items[] = [KeyedListTestRow("other", "other"), KeyedListTestRow("same", "ignored")]
    prepended = Bonito.wait_for() do
        evaljs_value(session, js"""(() => {
            const container = document.querySelector('.bonito-keyed-list');
            const rows = container.querySelectorAll('.keyed-list-test-row');
            return rows.length === 2 && rows[0].textContent === 'other' &&
                rows[1] === container.bonitoDOMChildren.original;
        })()""")
    end
    @test prepended == :success
    reverse!(items[])
    notify(items)
    reordered = Bonito.wait_for() do
        evaljs_value(session, js"""(() => {
            const container = document.querySelector('.bonito-keyed-list');
            return container.querySelector('.keyed-list-test-row') === container.bonitoDOMChildren.original;
        })()""")
    end
    @test reordered == :success
    items[] = KeyedListTestRow[]
    removed = Bonito.wait_for() do
        evaljs_value(session, js"document.querySelectorAll('.keyed-list-test-row').length") == 0
    end
    @test removed == :success

    items[] = [KeyedListTestRow(string(i), string(i)) for i in 1:64]
    @test Bonito.wait_for(() ->
        evaljs_value(session, js"document.querySelectorAll('.keyed-list-test-row').length") == 64
    ) == :success
    evaljs_value(session, js"""(() => {
        const container = document.querySelector('.bonito-keyed-list');
        const list = container.bonitoDOMChildren;
        const update = list.update.bind(list);
        list.originalRows = [...container.children];
        list.updates = 0;
        list.update = (...args) => {
            list.updates++;
            update(...args);
        };
        return true;
    })()""")
    order = [1:8; 32:-1:9; 33:40; 63:-1:41]
    items[] = items[][order]
    bulk_updated = Bonito.wait_for() do
        evaljs_value(session, js"""(() => {
            const container = document.querySelector('.bonito-keyed-list');
            const list = container.bonitoDOMChildren;
            const rows = [...container.children];
            const order = $order;
            return list.updates === 1 && rows.length === order.length &&
                rows.every((row, i) => row === list.originalRows[order[i] - 1]);
        })()""")
    end
    @test bulk_updated === :success
end
