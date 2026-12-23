@testset "strings interpolated into js are string literals" begin
    # They used to be wrapped in single quotes, unescaped: a quote in the value
    # ended the literal (a shell command like `X='a' sh` broke the whole script),
    # and anything after it ran as code.
    render(x) = sprint(io -> Bonito.print_js_code(io, x, Bonito.JSSourceContext()))
    for x in ("plain", "it's", "say \"hi\"", "back\\slash", "two\nlines\r", "tab\tbell\a",
              "</script><script>alert(1)</script>", "sep\u2028\u2029", "ünïcødé ✓", "")
        @test Bonito.JSON.parse(render(x)) == x
    end
    @test render(:sym) == "\"sym\""
    cmd = "curl x | CRED='w-1' sh"
    @test render(js"f($(cmd))") == "f(\"curl x | CRED='w-1' sh\")"
end

@testset "Slider value snapping" begin
    # A `value=` that isn't bit-exact on the grid must snap to the nearest tick
    # (or clamp), not crash with `invalid index: nothing`. Regression for
    # `Slider(range(0, 2π, 100); value=π)` & friends.
    @test Bonito.Slider(1:10).index[]            == 1     # default = first
    @test Bonito.Slider(1:10; value=5).index[]   == 5     # exact match
    @test Bonito.Slider(1:10; value=0).index[]   == 1     # below range → clamp low
    @test Bonito.Slider(1:10; value=99).index[]  == 10    # above range → clamp high
    @test Bonito.Slider(0:0.1:1; value=0.7000001).value[] ≈ 0.7  # float not bit-exact → nearest
    @test Bonito.Slider(range(0, 2π, length=100); value=π).index[] == 50
    @test Bonito.Slider([:a, :b, :c]; value=:b).index[] == 2      # non-numeric exact
end

@testset "Asset value equality dedup" begin
    # `Asset(path)` builds a fresh struct each call; without value equality two
    # Assets of the same file wouldn't dedup in an `OrderedSet`.
    dir = mktempdir()
    fa = joinpath(dir, "a.js"); write(fa, "export const a = 1;")
    fb = joinpath(dir, "b.js"); write(fb, "export const b = 2;")
    @test Bonito.Asset(fa) == Bonito.Asset(fa)
    @test hash(Bonito.Asset(fa)) == hash(Bonito.Asset(fa))
    @test Bonito.Asset(fa) !== Bonito.Asset(fa)          # still distinct objects
    @test Bonito.Asset(fa) != Bonito.Asset(fb)           # different file → distinct
    s = Bonito.OrderedSet{Bonito.Asset}()
    push!(s, Bonito.Asset(fa)); push!(s, Bonito.Asset(fa)); push!(s, Bonito.Asset(fb))
    @test length(s) == 2
end

@testset "basic session rendering" begin
    # Use no connection, since otherwise the session will be added to
    # The global running HTTP server
    session = OfflineSession()
    obs1 = Observable(1)
    TestLib = Bonito.BonitoLib
    dom = App(DOM.div(test=obs1, onload=js"$(TestLib).lol()"))
    sdom = Bonito.session_dom(session, dom; init=false) # Init false to not inline messages
    msg = Bonito.fused_messages!(session)
    data = Bonito.SerializedMessage(session, msg)
    decoded = only(m for m in msg[:payload] if m.data["msg_type"] == Bonito.OnjsCallback)
    mapped = obs1.listeners[1][2].result # we map(render, obs1) when rendering attributes, so only that will be in the session
    @test haskey(session.session_objects, mapped.id)
    # Obs registered correctly
    @test mapped.listeners[1][2] isa Bonito.JSUpdateObservable
    session_cache = decoded.cache
    @test session_cache isa Bonito.SessionCache
    @test haskey(session_cache.objects, mapped.id)
    @test haskey(session.session_objects, mapped.id)

    # Will deregisters correctly on session close
    @test length(session.lifetime.listeners) == 1
    @test session.lifetime.listeners[1].observable === obs1
    @test hasproperty(session, :deregister_callbacks)
    @test session.deregister_callbacks === session.lifetime.listeners
    @test occursin("Bonito.update_node_attribute", string(decoded.data["payload"]))
    close(session)
    @test isempty(obs1.listeners)
    @test isempty(mapped.listeners)
end

@testset "Session adopts its supplied deregistration callbacks" begin
    observable = Observable(0)
    value = Ref(0)
    callbacks = [on(x -> value[] = x, observable)]
    session = Session(NoConnection(); asset_server=NoServer(), deregister_callbacks=callbacks)
    try
        @test session.deregister_callbacks === callbacks
        @test session.lifetime.lock === Bonito.deletion_lock(session)
        observable[] = 1
        @test value[] == 1
    finally
        close(session)
    end
    @test isempty(callbacks)
    observable[] = 2
    @test value[] == 1
end

struct DebugConnection <: Bonito.FrontendConnection
    io::IOBuffer
end

DebugConnection() = DebugConnection(IOBuffer())
Base.write(connection::DebugConnection, bytes::AbstractVector{UInt8}) = write(connection.io, bytes)
Base.isopen(connection::DebugConnection) = isopen(connection.io)
Base.close(connection::DebugConnection) = close(connection.io)
setup_connection(session::Session{DebugConnection}) = nothing

@testset "Session & Subsession rendering & cleanup" begin
    connection = DebugConnection()
    open_session = Bonito.Session(connection; asset_server=Bonito.NoServer())
    put!(open_session.connection_ready, true)
    @test isopen(open_session)
    Bonito.CURRENT_SESSION[] = open_session

    rslider = Bonito.RangeSlider(1:100; value=[10, 80])

    for obs_field in (:range, :value, :connect, :orientation, :tooltips, :ticks)
        obs = getfield(rslider, obs_field)
        @test isempty(obs.listeners)
    end

    sliderapp = Bonito.App(rslider);
    html = sprint() do io
        sub = Bonito.show(io, MIME"text/html"(), sliderapp)
        msg = Bonito.fused_messages!(sub)
        Bonito.serialize_binary(sub, msg)
    end

    @test length(open_session.children) == 1
    c_session = first(open_session.children)[2]
    # ID of div correctly set to child session
    @test occursin("id=\"$(c_session.id)\"", html)

    @testset "assets" begin
        @test length(c_session.session_objects) == 2
        @test isempty(open_session.imports)   # sub imports not copied onto the root
    end

    @testset "observable $(obs_field)" for obs_field in (:range, :value, :connect, :orientation, :tooltips, :ticks)
        obs = getfield(rslider, obs_field)
        @test length(obs.listeners) == 1
        if obs_field == :value
            @test haskey(open_session.session_objects, obs.id)
            @test obs.listeners[1][2] isa Bonito.JSUpdateObservable
        end
    end

    @testset "closing" begin
        close(c_session)
        # All listeners should get disconnected!
        for obs_field in (:range, :value, :connect, :orientation, :tooltips, :ticks)
            obs = getfield(rslider, obs_field)
            @test isempty(obs.listeners)
        end
        # all obs need to get removed
        @test isempty(c_session.session_objects)
        @test !haskey(open_session.children, c_session.id)
    end

    @testset "dependency re-include after close" begin
        # c_session was closed above; its deps went with its fragment, so a fresh
        # render must re-emit them and the root must not have retained anything.
        @test isempty(open_session.imports)
        html2 = sprint() do io
            sub = Bonito.show(io, MIME"text/html"(), sliderapp)
            Bonito.serialize_binary(sub, Bonito.fused_messages!(sub))
        end
        @test occursin("nouislider", html2)   # re-emitted for the new fragment

        id, session = first(open_session.children)
        close(session)
        @test isempty(open_session.imports)
        @test !haskey(open_session.children, session.id)
    end
end

function test_dangling_app()
    parent = OfflineSession()
    sub = Session(parent)
    init_dom = Bonito.session_dom(parent, App(nothing))
    app = App() do s
        obs = Observable(1)
        return evaljs(s, js"$(obs)")
    end
    sub_dom = Bonito.session_dom(sub, app)
    GC.gc(true)
    # If finalizer get triggered closing the session, there will be
    pso = parent.session_objects
    sso = sub.session_objects
    return !isempty(pso) && !isempty(sso) && all(v -> haskey(pso, v), collect(keys(sso)))
end

@testset "don't gc sessions for dangling apps" begin
    @test test_dangling_app()
    @test test_dangling_app()
end

@testset "observable update" begin
    obs1 = Observable(1)
    obs2 = Observable(2)
    obs3 = Observable(3)
    obs4 = Observable{Any}(4)

    function observable_update_app(s, r)
        evaljs(s, js"""
        $obs1.notify(0, true);
        $obs2.notify($obs1.value);
        $obs3.notify(12);
        $obs4.notify(null);
        """)
        return DOM.div()
    end

    testsession(observable_update_app; port=8555) do app
        @test obs1[] == 1
        @test obs2[] == 0
        @test obs3[] == 12
        @test obs4[] === nothing
    end
end

@testset "typed arrays from the browser" begin
    bytes = Observable{Any}(nothing)
    floats = Observable{Any}(nothing)
    nested = Observable{Any}(nothing)

    function typed_array_app(s, r)
        evaljs(s, js"""
        $bytes.notify(new Uint8Array([1, 2, 255]));
        $floats.notify(new Float32Array([1.5, -2]));
        const view = new Uint8Array(new ArrayBuffer(8), 2, 3).fill(7);
        $nested.notify({data: view, list: [new Int32Array([-1, 5])], n: 3});
        """)
        return DOM.div()
    end

    testsession(typed_array_app; port=8556) do app
        @test bytes[] isa Vector{UInt8}
        @test bytes[] == UInt8[1, 2, 255]
        @test floats[] isa Vector{Float32}
        @test floats[] == Float32[1.5, -2]
        @test nested[]["data"] == UInt8[7, 7, 7]
        @test nested[]["list"][1] isa Vector{Int32}
        @test nested[]["list"][1] == Int32[-1, 5]
        @test nested[]["n"] == 3
    end
end

# @testset "" begin
#     obs2 = Observable("hey")
#     obs[] = App() do s
#         global sub = s
#         DOM.div("hehe", js"$(obs2).on(x=> console.log(x))")
#     end;

#     @test session.children[sub.id] === sub
#     @test sub.session_objects[obs2.id] == nothing
#     @test haskey(session.session_objects, obs2.id)
#     @test haskey(session.observables, obs2.id)
#     Bonito.evaljs_value(session, js"""(()=>{
#         return Bonito.Sessions.GLOBAL_OBJECT_CACHE[$(obs2.id)][1]
#     })()""")

#     obs[] = App(()-> DOM.div("hoehoe", js"console.log('please delete old session?')"));
#     @test !haskey(session.children, sub.id)
#     @test !haskey(session.session_objects, obs2.id)
#     @test !haskey(session.observables, obs2.id)

#     @test Bonito.evaljs_value(session, js"""(()=>{
#         const a = $(obs2.id) in Bonito.Sessions.GLOBAL_OBJECT_CACHE
#         const b = $(sub.id) in Bonito.Sessions.SESSIONS
#         return !a && !b
#     })()""")

#     session.observables

#     Bonito.evaljs_value(session, js"""(()=>{
#         return Bonito.Sessions.GLOBAL_OBJECT_CACHE.length
#     })()""")

#     color = Observable("color: red;")
#     text = Observable("hehe")
#     app = App() do
#         DOM.div(text; style=color)
#     end;

#     parent = Session()
#     Bonito.session_dom(parent, app)

#     @test haskey(parent.observables, color.id)
#     @test haskey(parent.observables, text.listeners[1][2].html.id)

#     session = Session(parent)

#     new_obs = Observable([1,23,])
#     app2 = App() do
#         DOM.div(js"$new_obs"; style=color)
#     end;
#     dom = Bonito.session_dom(session, app2)

#     msg = Bonito.fused_messages!(session)
#     ser_msg = Bonito.serialize_cached(session, msg)

#     @test Bonito.root_session(session) == parent
#     @test Bonito.root_session(session) !== session

#     # Session shouldn't own, color
#     @test !haskey(session.session_objects, color.id)
#     @test session.session_objects[new_obs.id] == nothing
#     @test haskey(parent.session_objects, new_obs.id)
#     close(session)

#     @test isempty(session.session_objects)
#     @test !isopen(session)
#     # New obs the session brought in should stay:
#     @test !haskey(parent.session_objects, new_obs.id)
#     @test haskey(parent.session_objects, color.id)

# end
