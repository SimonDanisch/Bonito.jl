module DOM

using Hyperscript
using Observables: Observable
import ..SERVES_WASM

# Every DOM call builds its node through one compiled path. Hyperscript's
# `m(tag, children...; attrs...)` hands `Node` each call's own tuple of child
# types and its own keyword set, so `Node`, `processchildren`, `flat` and
# `processattrs` were compiled again for every combination (BonitoAgents'
# precompile made ~2600 such copies, 9% of its compile time). Collected into a
# `Vector{Any}` and a `Vector{Pair{Symbol,Any}}`, the same node comes out of one.
# `@nospecialize` alone only stops native specialization: inference still ran
# once per call site's argument types (354 times in BonitoAgents' precompile,
# 13 s, plus Julia's compiler compiling its splat inference for each), so these
# are `@nospecializeinfer` as well.
Base.@nospecializeinfer function build_node(ctx::Hyperscript.Context, tag::String, @nospecialize(children), @nospecialize(attrs))
    if SERVES_WASM && ctx isa Hyperscript.HTMLSVG
        return build_wasm_node(ctx, String(strip(tag)), children, attrs)
    end
    return Hyperscript.Node(ctx, tag, Any[children...], Pair{Symbol,Any}[attribute_pairs(attrs)...])
end

# The keyword attributes as pairs: a DOM function gets them as a named tuple (see below)
attribute_pairs(@nospecialize(attrs)) = attrs isa NamedTuple ? pairs(attrs) : attrs

# An HTML or SVG node, which is every node Bonito's DOM functions make, is built here
# directly: the same node as Hyperscript's constructor makes, without its generic pipeline
# (a generator of normalized attributes into a `Dict`, children flattened through vectors
# of their own, an attribute name made anew from its symbol for every node), which is most
# of what rendering a page costs where Julia runs as WebAssembly. Its rules for HTML and
# SVG: the tag is not empty (and stripped already: `m` strips a tag it is given, the DOM
# functions' tags are their names); a keyword attribute's name is the camelCase one
# of SVG or the kebab-case of the keyword (the same for every tag), and has no spaces; a
# float value is not NaN; children are flattened (tuples, arrays and generators, not
# ranges); a void tag has none.
#
# The children (a tuple) and the keyword attributes (a named tuple, or pairs) are of
# another type at every call, which this one compiled path does not know: they are read
# with `nfields` and `getfield`, which need no dispatch, where iterating them would
# dispatch for every child and attribute (and in WebAssembly look the method up anew).
Base.@nospecializeinfer function build_wasm_node(ctx::Hyperscript.HTMLSVG, name::String, @nospecialize(children), @nospecialize(attrs))
    # (Hyperscript's error for an empty tag)
    isempty(name) && return Hyperscript.Node(ctx, name, Any[children...], Pair{Symbol,Any}[attribute_pairs(attrs)...])
    kids = Any[]
    if children isa Tuple
        for i in 1:nfields(children)
            child = getfield(children, i)
            # What is not flattened as it is, without a dispatch. (`isa` of a node, text or
            # an observable compares types; of an abstract type it runs Julia's subtyping.)
            flattened = !(child isa Union{Hyperscript.Node{Hyperscript.HTMLSVG},String} || child isa Observable) &&
                        (child isa Union{Base.Generator,Tuple} || (child isa AbstractArray && !(child isa AbstractRange)))
            flattened ? flatten_child!(kids, child) : push!(kids, child)
        end
    else
        foreach(child -> flatten_child!(kids, child), children)
    end
    isempty(kids) || !Hyperscript.isvoid(name) || Hyperscript.validatechild(ctx, name, first(kids))
    attributes = Dict{String,Any}()
    data = attrs isa Base.Pairs ? values(attrs) : attrs
    if data isa NamedTuple
        # The names, the first parameter of `NamedTuple{names, types}`: `keys` would find
        # them by intersecting types, `fieldname` with dispatches, for every node.
        names = (typeof(data)::DataType).parameters[1]::Tuple
        for i in 1:nfields(data)
            node_attribute!(attributes, ctx, name, getfield(names, i)::Symbol, getfield(data, i))
        end
    else
        foreach(((key, value),) -> node_attribute!(attributes, ctx, name, key::Symbol, value), data)
    end
    return Hyperscript.Node{Hyperscript.HTMLSVG}(ctx, name, kids, attributes)
end

Base.@nospecializeinfer function node_attribute!(attributes::Dict{String,Any}, ctx::Hyperscript.HTMLSVG, tag::String, key::Symbol,
                                                 @nospecialize(value))
    attribute = attribute_name(key)
    # (text and observables, most values, without subtyping for the test of a NaN)
    nan = !(value isa String || value isa Observable) && value isa AbstractFloat && isnan(value)
    if attribute === nothing || nan
        # (Hyperscript's own way, with its error for a name with spaces or a NaN)
        Hyperscript.validateattr(ctx, tag, Hyperscript.normalizeattr(ctx, tag, key => value))
        attribute = attribute_name(key)
    end
    attributes[attribute::String] = value
    return attributes
end

flatten_child!(kids::Vector{Any}, @nospecialize(child)) = push!(kids, child)
flatten_child!(kids::Vector{Any}, child::AbstractRange) = push!(kids, child)
function flatten_child!(kids::Vector{Any}, child::Union{Base.Generator,Tuple,AbstractArray})
    for each in child
        flatten_child!(kids, each)
    end
    return kids
end

# The normalized HTML or SVG attribute name of each keyword. Names with spaces map to nothing.
const ATTRIBUTE_NAMES = Dict{Symbol,Union{Nothing,String}}()
const ATTRIBUTE_NAMES_LOCK = ReentrantLock()

attribute_name(key::Symbol) = @lock ATTRIBUTE_NAMES_LOCK get!(ATTRIBUTE_NAMES, key) do
    attribute = first(Hyperscript.normalizeattr(Hyperscript.DEFAULT_HTMLSVG_CONTEXT, "", key => nothing))
    return any(isspace, attribute) ? nothing : attribute
end

# `DOM.m` is Hyperscript's `m` (same signatures, same node) through that one path,
# for every tag without a function of its own: markdown, WGLMakie's canvas.
Base.@nospecializeinfer m(tag::AbstractString, @nospecialize(args...); @nospecialize(kw...)) =
    build_node(Hyperscript.DEFAULT_HTMLSVG_CONTEXT, String(tag), args, kw)
Base.@nospecializeinfer m(ctx::Hyperscript.Context, tag::AbstractString, @nospecialize(args...); @nospecialize(kw...)) =
    build_node(ctx, String(tag), args, kw)

# Define name(children...; attributes...) to build a node with the given tag and context.
# The Core.kwcall method passes the NamedTuple straight to build_node, saving the
# Base.Pairs construction that Julia normally generates for a keyword splat.
macro node_function(name, tag, context)
    if !SERVES_WASM
        return esc(:(Base.@nospecializeinfer $name(@nospecialize(args...); @nospecialize(kw...)) =
            build_node($context, $tag, args, kw)))
    end
    return esc(quote
        Base.@nospecializeinfer $name(@nospecialize(args...)) = build_wasm_node($context, $tag, args, (;))
        Base.@nospecializeinfer Core.kwcall(@nospecialize(attributes::NamedTuple), ::typeof($name), @nospecialize(args...)) =
            build_wasm_node($context, $tag, args, attributes)
    end)
end

for node in [:a, :abbr, :address, :area, :article, :aside, :audio, :b,
    :base, :bdi, :bdo, :blockquote, :body, :br, :button, :canvas,
    :code, :col, :colgroup, :data, :datalist, :caption, :cite,
    :dd, :del, :details, :dfn, :dialog, :div, :dl, :dt, :em, :embed,
    :figcaption, :figure, :footer, :form, :h1, :h2, :fieldset,
    :h3, :h4, :h5, :h6, :head, :header, :hgroup, :hr, :html, :i, :iframe,
    :input, :ins, :kbd, :label, :legend, :li, :link, :img,
    :main, :map, :mark, :math, :menu, :menuitem, :meta, :meter, :nav,
    :object, :ol, :optgroup, :option, :output, :p, :param, :noscript,
    :picture, :pre, :progress, :q, :rb, :rp, :rt, :rtc, :ruby, :s, :samp,
    :section, :select, :slot, :small, :source, :span,
    :strong, :sub, :summary, :sup, :svg, :table, :tbody, :td, :template,
    :textarea, :tfoot, :th, :thead, :time, :title, :tr,
    :track, :u, :ul, :var, :video, :wbr, :font]

    node_name = string(node)
    unesc = Symbol(node_name * "_unesc")
    @eval @node_function $node $node_name Hyperscript.DEFAULT_HTMLSVG_CONTEXT
    @eval @node_function $unesc $node_name Hyperscript.NOESCAPE_HTMLSVG_CONTEXT
end

@node_function style "style" Hyperscript.NOESCAPE_HTMLSVG_CONTEXT
@node_function script "script" Hyperscript.NOESCAPE_HTMLSVG_CONTEXT
Base.@deprecate um(tag, args...; kw...) m(tag, args...; kw...)

Base.@nospecializeinfer function m_unesc(tag::AbstractString, @nospecialize(args...); @nospecialize(kw...))
    build_node(Hyperscript.NOESCAPE_HTMLSVG_CONTEXT, String(tag), args, kw)
end

end

using .DOM

module SVG
# Sadly, SVG isn't that easy to serialize, since it shares tags with HTML,
# but needs to be created via createElementNS. See: http://zhangwenli.com/blog/2017/07/26/createelementns/
# Since it's hard to recognize when to use `createElementNS`, we just make users use `SVG.tagname` to create SVG,
# so we can deserialize it correctly in JS!

using Hyperscript

const SVG_TAGS = [
    :a, :animate, :animateMotion, :animateTransform, :circle, :clipPath, :defs, :desc,
    :discard, :ellipse, :feBlend, :feColorMatrix, :feComponentTransfer, :feComposite, :feConvolveMatrix, :feDiffuseLighting,
    :feDisplacementMap, :feDistantLight, :feDropShadow, :feFlood, :feFuncA, :feFuncB, :feFuncG, :feFuncR,
    :feGaussianBlur, :feImage, :feMerge, :feMergeNode, :feMorphology, :feOffset, :fePointLight, :feSpecularLighting, :feSpotLight,
    :feTile, :feTurbulence, :filter, :foreignObject, :g, :image, :line, :linearGradient,
    :marker, :mask, :metadata, :mpath, :path, :pattern, :polygon, :polyline,
    :radialGradient, :rect, :script, :set, :stop, :style, :svg, :switch, :symbol, :text, :textPath, :title, :tspan, :use, :view,
]

# Tags deprecated by W3 spec
const DEPRECATED_TAGS = [
    :altGlyph, :altGlyphDef, :altGlyphItem, :cursor, Symbol("font-face-format"), Symbol("font-face-name"), Symbol("font-face-src"),
    Symbol("font-face-uri"), Symbol("font-face"), :font, :glyphRef, :hkern, :glyph, Symbol("missing-glyph"), :tref, :vkern,
]

import ..DOM

# One compiled path for every SVG node, as for DOM's (see `DOM.build_node`).
Base.@nospecializeinfer svg_node(tag::String, @nospecialize(args), @nospecialize(kw)) =
    DOM.build_node(Hyperscript.DEFAULT_HTMLSVG_CONTEXT, tag, args, Pair{Symbol,Any}[:juliasvgnode => true, kw...])

for tag in SVG_TAGS
    @eval Base.@nospecializeinfer $(tag)(@nospecialize(args...); @nospecialize(kw...)) = svg_node($(string(tag)), args, kw)
end

for tag in DEPRECATED_TAGS
    @eval Base.@nospecializeinfer function $(tag)(@nospecialize(args...); @nospecialize(kw...))
        @warn($("tag $(tag) is deprecated by the SVG standard. It's highly recommend to avoid it."))
        return svg_node($(string(tag)), args, kw)
    end
end

end

using .SVG

selector(node) = js"(Bonito.lookup_node($(uuid(node))))"

# default turn attributes into strings
attribute_render(session::Session, parent, attribute::String, x) = string(x)
attribute_render(session::Session, parent, attribute::String, x::Nothing) = x
attribute_render(session::Session, parent, attribute::String, x::Bool) =
    is_boolean_attribute(attribute) ? x : string(x)


function attribute_render(session::Session, parent, attribute::String, obs::Observable)
    rendered = map(session, obs) do value
        attribute_render(session, parent, attribute, value)
    end
    onjs(session, rendered, js"""value => {
        Bonito.update_node_attribute($(parent), $attribute, value);
    }""")
    return rendered[]
end

struct DontEscape
    x::Any
end

function Hyperscript.printescaped(io::IO, x::DontEscape, escapes)
    print(io, x.x)
end

# DontEscape's whole purpose is to be serialised by `Hyperscript.printescaped`
# above, with no HTML-escaping. But `render_node` walks every child through
# `jsrender(session, elem)` first, and without a method for `DontEscape` the
# default mime fallback kicks in: it `repr`s the object and wraps the result
# in a `<span class="text-plain">` — i.e. the rendered output literally shows
# `Bonito.DontEscape("<img ...>")` instead of passing the raw HTML through.
# Returning the value unchanged keeps it in the children list so the final
# Hyperscript serialization can hit the `printescaped` overload.
jsrender(session::Session, x::DontEscape) = x
jsrender(x::DontEscape) = x
attribute_render(::Session, parent, attribute::String, x::DontEscape) = x

function attribute_render(session::Session, parent, attribute::String, jss::JSCode)
    # `jss` often ends in `;` (e.g. Button onclick is `event=>obs.notify(true);`),
    # which would be invalid inside `(...)` if we wrapped it as a call argument —
    # so we inline the handler into a block-statement guard instead.
    src = String(something(jss.file, ""))
    func = js"""{const e=$(parent);if(e){e[$attribute]=$(jss)}else{console.warn('Bonito: skip '+$attribute+' from '+$src)}}"""
    evaljs(session, JSCode(func.source, jss.file))
    return ""
end

function attribute_render(session::Session, parent, ::String, asset::AbstractAsset)
    if parent isa Hyperscript.Node{Hyperscript.CSS}
        # css seems to require an url object
        return "url($(url(session, asset)))"
    else
        return url(session, asset)
    end
end

render_node(session::Session, x) = x

const BOOLEAN_ATTRIUTES = Set([
    "allowfullscreen",
    "allowpaymentrequest",
    "async",
    "autofocus",
    "autoplay",
    "checked",
    "controls",
    "default",
    "defer",
    "disabled",
    "formnovalidate",
    "hidden",
    "ismap",
    "itemscope",
    "loop",
    "multiple",
    "muted",
    "nomodule",
    "novalidate",
    "open",
    "readonly",
    "required",
    "reversed",
    "selected",
    "typemustmatch"
])

is_boolean_attribute(attribute::String) = attribute in BOOLEAN_ATTRIUTES

dom_renderer(::FrontendConnection) = nothing

render_node(session::Session, node::Node) = render_node(dom_renderer(connection(session)), session, node)

function render_node(::Nothing, session::Session, node::Node)
    # give each node a unique id inside the dom
    node_children = children(node)
    # this could be uuid!, since it adds a uuid if not present
    # we didn't add a `!` since from the user perspective it should be treated as non mutating
    # Anyways, calling it here makes sure, that every rendered node has a unique id we can
    # use for e.g. `evaljs(session, js"$(node)")`
    # It's important that the uuid gets added before rendering because otherwise `evaljs(session, js"$(node)")`
    # won't work in a dynamic context
    uuid(session, node)
    node_attrs = Hyperscript.attrs(node)
    isempty(node_children) && isempty(node_attrs) && return node

    new_attributes = Dict{String,Any}()
    newchildren = []
    for elem in node_children
        new_elem = jsrender(session, elem)
        !isnothing(new_elem) && push!(newchildren, new_elem)
    end
    new_attributes["data-jscall-id"] = uuid(session, node)
    new_node = Node(Hyperscript.context(node),
                    Hyperscript.tag(node),
                    newchildren,
                    new_attributes)
    for (k, v) in node_attrs
        rendered = attribute_render(session, new_node, k, v)
        # We code nothing to mean omitting the attribute!
        if is_boolean_attribute(k)
            if rendered isa Bool
                if rendered
                    # only add attribute if true!
                    new_attributes[k] = true
                end
            else
                error("Boolean attribute $(k) expects a boolean! Found: $(typeof(rendered))")
            end
        else
            new_attributes[k] = rendered
        end
    end
    return new_node
end

# jsrender(session, x) will be called anywhere...
# if there is nothing sessions specific in the dom, fallback to jsrender without session
function jsrender(session::Session, node::Node)
    render_node(session, node)
end

function uuid(session::Union{Nothing,Session}, node::Node)
    return get!(Hyperscript.attrs(node), "data-jscall-id") do
        if isnothing(session)
            return string(rand(UInt64))
        else
            root = root_session(session) # counter needs to be unique to root session
            # Atomic so concurrent renders never hand out the same id.
            raw = string(Threads.atomic_add!(root.dom_uuid_counter, 1) + 1)
            # A proxied (worker) session's dom ids share the browser's one
            # `data-jscall-id` namespace with the host's — and both counters
            # start at 1, so they WOULD collide. Prefix with the worker
            # namespace (empty/zero-cost for normal sessions). See connection/proxy.jl.
            prefix = id_prefix(connection(session))
            return isempty(prefix) ? raw : string(prefix, "/", raw)
        end
    end
end

jsrender(x::Hyperscript.Styled) = x

struct SerializedNode
    tag::String
    children::Vector{Any}
    attributes::Dict{String,Any}
end

function SerializedNode(session::Session, any)
    node = jsrender(session, any)
    if node isa Node
        return SerializedNode(session, node)
    else
        return node
    end
end

function SerializedNode(session::Session, node::Node)
    # give each node a unique id inside the dom
    node_children = children(node)
    uuid(session, node)
    node_attrs = Hyperscript.attrs(node)

    tag = Hyperscript.tag(node)

    isempty(node_children) && isempty(node_attrs) && return SerializedNode(tag, node_children, node_attrs)

    new_attributes = Dict{String,Any}()
    newchildren = []
    for child in node_children
        node = jsrender(session, child)
        if node isa Node
            push!(newchildren, SerializedNode(session, node))
        elseif !isnothing(node)
            push!(newchildren, node)
        end
    end
    for (k, v) in node_attrs
        rendered = attribute_render(session, node, k, v)
        # We code nothing to mean omitting the attribute!
        if is_boolean_attribute(k)
            if rendered isa Bool
                if rendered
                    # only add attribute if true!
                    new_attributes[k] = true
                end
            else
                error("Boolean attribute $(k) expects a boolean! Found: $(typeof(rendered))")
            end
        else
            new_attributes[k] = rendered isa DontEscape ? rendered.x : rendered
        end
    end
    return SerializedNode(tag, newchildren, new_attributes)
end
