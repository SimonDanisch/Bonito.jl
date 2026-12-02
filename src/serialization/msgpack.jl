
# MsgPack doesn't natively support Float16
MsgPack.msgpack_type(::Type{Float16}) = MsgPack.FloatType()
MsgPack.to_msgpack(::MsgPack.FloatType, x::Float16) = Float32(x)


MsgPack.msgpack_type(::Type{<: AbstractVector{<: JSTypedNumber}}) = MsgPack.ExtensionType()

function real_unsafe_write(io::IOBuffer, data::Array{T}) where T
    @assert isbitstype(T)
    # Delegate to Base's `unsafe_write`, which owns all ensureroom/offset/size
    # bookkeeping. The previous hand-rolled version clamped the size update to the
    # available room but still `unsafe_copyto!`'d the *full* byte count, so a
    # too-small buffer overflowed `io.data` and corrupted the heap (segfault).
    GC.@preserve data begin
        return Int(Base.unsafe_write(io, Ptr{UInt8}(pointer(data)), UInt(sizeof(data))))
    end
end

convert_for_write(x::Array) = x
convert_for_write(x::Base.ReinterpretArray) = x.parent
convert_for_write(x::AbstractArray) = collect(x)
convert_for_write(x::AbstractArray{Float16,N}) where {N} = convert(Array{Float32,N}, x)
convert_for_write(x::Array{Float16,N}) where {N} = convert(Array{Float32,N}, x)

array_tag(::Type{<: Float16}) = array_tag(Float32)

for (IDX, T) in enumerate(JSTypedArrayEltypes)
    @eval begin
        array_tag(::Type{$T}) = $(Int8(IDX + 0x10))
        function MsgPack.pack_type(io, ::MsgPack.ExtensionType, x::AbstractVector{$T})
            type = $(Int8(IDX + 0x10))
            array = convert_for_write(x)::Vector
            MsgPack.write_extension_header(io, sizeof(array), type)
            real_unsafe_write(io, array)
        end
    end
end

MsgPack.msgpack_type(::Type{<: AbstractVector{Float16}}) = MsgPack.ExtensionType()

function MsgPack.pack_type(io, ext::MsgPack.ExtensionType, x::AbstractVector{Float16})
    return MsgPack.pack_type(io, ext, convert(Vector{Float32}, x))
end

const ARRAY_TAG = Int8(99)
MsgPack.msgpack_type(::Type{<: AbstractArray{<: Union{Float16, JSTypedNumber}}}) = MsgPack.ExtensionType()

_eltype(x) = eltype(x) == Float16 ? Float32 : Float16


function MsgPack.pack_type(io, ::MsgPack.ExtensionType, x::AbstractArray{<:Union{Float16,JSTypedNumber}})
    array = convert_for_write(x)
    dims = pack(UInt32[size(x)...])
    f = MsgPack.ArrayFixFormat(MsgPack.magic_byte_min(MsgPack.ArrayFixFormat) | UInt8(2))
    tagtype = array_tag(eltype(x))
    # Size of the final binary array we attach to the extension
    nbytes = sizeof(f.byte) + sizeof(dims) + MsgPack.ext_header_size(sizeof(array)) + sizeof(array)
    MsgPack.write_extension_header(io, nbytes, ARRAY_TAG)
    write(io, f.byte)
    real_unsafe_write(io, dims)
    MsgPack.write_extension_header(io, sizeof(array), tagtype)
    real_unsafe_write(io, array)
end

const OBSERVABLE_TAG = Int8(101)
const JSCODE_TAG = Int8(102)
# 103 was RETAIN_TAG — removed in the cache-refcount refactor
const CACHE_KEY_TAG = Int8(104)
const DOM_NODE_TAG = Int8(105)
const SESSION_CACHE_TAG = Int8(106)
const SERIALIZED_MESSAGE_TAG = Int8(107)
const RAW_HTML_TAG = Int8(108)
const TRACKING_ONLY_TAG = Int8(109)

MsgPack.msgpack_type(::Type{<: SerializedObservable}) = MsgPack.ExtensionType()

function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::SerializedObservable)
    return MsgPack.Extension(OBSERVABLE_TAG, pack([x.id, x.value]))
end

MsgPack.msgpack_type(::Type{<: Observable}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::Observable)
    return MsgPack.Extension(OBSERVABLE_TAG, pack([x.id, x[]]))
end

MsgPack.msgpack_type(::Type{SerializedJSCode}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::SerializedJSCode)
    return MsgPack.Extension(JSCODE_TAG, pack([x.interpolated_objects, x.source, x.julia_file]))
end

MsgPack.msgpack_type(::Type{CacheKey}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::CacheKey)
    return MsgPack.Extension(CACHE_KEY_TAG, pack(x.key))
end

MsgPack.msgpack_type(::Type{TrackingOnly}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::TrackingOnly)
    return MsgPack.Extension(TRACKING_ONLY_TAG, pack(x.key))
end

MsgPack.msgpack_type(::Type{SerializedNode}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::SerializedNode)
    return MsgPack.Extension(DOM_NODE_TAG, pack([x.tag, x.children, x.attributes]))
end

MsgPack.msgpack_type(::Type{Base.HTML{String}}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::Base.HTML)
    return MsgPack.Extension(RAW_HTML_TAG, pack(x.content))
end

# ── SessionIO forwarding + pack_extension! API ─────────────────────────────
#
# SessionIO is defined in types.jl. Here we wire it up as a writable IO that
# routes through a stack of reusable layers — so nested msgpack Extension
# payloads can be packed without allocating an IOBuffer per layer, and large
# arrays are not copied into the message at all.

@inline current_layer(s::SessionIO) = @inbounds s.layers[s.depth + 1]
@inline current_buffer(s::SessionIO) = current_layer(s).bytes

# Arrays of at least this many bytes are pieces of a message of their own; so are
# the bytes of a layer that has grown to it when its extension is closed.
const PIECE_SIZE = 2^16

# Only override the two write methods that the rest of Julia's IO machinery
# funnels through: a direct byte write and the bulk unsafe_write. Real / String /
# Array writes in `Base` all reduce to one of these, so we don't have to
# enumerate them (and avoid ambiguity with Base's specialized `write(::IO, ::Int8)`
# etc.).
@inline Base.write(s::SessionIO, x::UInt8) = write(current_buffer(s), x)
@inline Base.unsafe_write(s::SessionIO, p::Ptr{UInt8}, n::UInt) = unsafe_write(current_buffer(s), p, n)
# Typed-array fast paths in this module's `pack_type` overrides call
# `real_unsafe_write` directly on the IO: a small array is copied into the active
# layer, a large one becomes a piece of the message, not copied.
function real_unsafe_write(s::SessionIO, data::Array)
    sizeof(data) < PIECE_SIZE && return real_unsafe_write(current_buffer(s), data)
    layer = current_layer(s)
    cut!(layer)
    push!(layer.pieces, data)
    return sizeof(data)
end

"The bytes written to `layer` since its last piece become a piece of their own."
function cut!(layer::PackLayer)
    bytes = layer.bytes
    bytes.size == 0 && return nothing
    piece = Vector{UInt8}(undef, bytes.size)
    GC.@preserve bytes unsafe_copyto!(pointer(piece), pointer(bytes.data), bytes.size)
    push!(layer.pieces, piece)
    reset_for_reuse!(bytes)
    return nothing
end

Base.sizeof(layer::PackLayer) = layer.bytes.size + sum(sizeof, layer.pieces; init=0)

"""
    take!(s::SessionIO) -> Vector{Array}

The pieces of the message packed with `s`, in order; `s` is empty afterwards.
"""
function Base.take!(s::SessionIO)
    layer = s.layers[1]
    cut!(layer)
    pieces = copy(layer.pieces)
    empty!(layer.pieces)
    return pieces
end

@inline function reset_for_reuse!(io::IOBuffer)
    # Reset position without dropping the backing buffer, so the next message
    # reuses the capacity instead of re-growing. (No need to go through
    # take!/truncate — those keep the capacity too but do extra work.)
    io.size = 0
    io.ptr  = 1
    return nothing
end

# Scratch buffers up to this size are kept for reuse; bigger ones (a one-off
# WGLMakie scene etc.) are dropped on return so they don't pin MBs on a pooled IO.
const MAX_SCRATCH_REUSE = 2^20  # 1 MiB

function trim_scratches!(s::SessionIO; maxsize=MAX_SCRATCH_REUSE)
    # An IOBuffer's backing is a fixed-size Memory (no in-place resize), so swap
    # any layer whose buffer a big message grew past the cap for a fresh small one.
    # Layers under the cap are left untouched and keep getting reused.
    map!(s.layers, s.layers) do layer
        length(layer.bytes.data) > maxsize ? PackLayer() : layer
    end
    return nothing
end

# One IO per in-flight message; a re-entrant/concurrent pack finds the pool empty
# and makes a fresh one.
function acquire_pack_io!(pool::PackIOPool)
    return @lock pool.lock begin
        isempty(pool.free) ? SessionIO() : pop!(pool.free)
    end
end

# Reset + trim, then return to the pool. Always called (even on a pack error) so
# the next acquire gets a clean IO.
function release_pack_io!(pool::PackIOPool, s::SessionIO)
    s.depth = 0
    trim_scratches!(s)                # swap out any oversized buffers
    for layer in s.layers             # reset the rest for reuse
        reset_for_reuse!(layer.bytes)
        empty!(layer.pieces)          # (left over by a pack that threw)
    end
    @lock pool.lock begin
        push!(pool.free, s)
    end
    return nothing
end

"""
    pack_extension!(f, s::SessionIO, tag::Int8)

Open a nested-extension scope: moves to the next layer of `s`, runs `f()` (which
writes the payload via `pack(s, ...)` / `write(s, ...)`), then emits
`[ext_header(tag, payload_size), payload]` to the layer below. A small payload is
copied there; one with pieces, or grown to `PIECE_SIZE`, is handed on as pieces.

No try/finally — on error, `release_pack_io!` resets the SessionIO before it
returns to the pool.
"""
function pack_extension!(f, s::SessionIO, tag::Int8)
    s.depth += 1
    # Grow the layer stack lazily.
    s.depth < length(s.layers) || push!(s.layers, PackLayer())
    inner = current_layer(s)
    f()
    # Pop FIRST so write_extension_header writes into the parent layer.
    s.depth -= 1
    outer = current_layer(s)
    MsgPack.write_extension_header(outer.bytes, sizeof(inner), tag)
    payload = inner.bytes
    if isempty(inner.pieces) && payload.size < PIECE_SIZE
        GC.@preserve payload unsafe_write(outer.bytes, pointer(payload.data), UInt(payload.size))
        reset_for_reuse!(payload)
    else
        cut!(outer)
        cut!(inner)
        append!(outer.pieces, inner.pieces)
        empty!(inner.pieces)
    end
    return nothing
end

MsgPack.msgpack_type(::Type{SessionCache}) = MsgPack.ExtensionType()

# Wire format: Extension(SESSION_CACHE_TAG, msgpack array of 3 elements
# [session_id, session_type, Extension(18){packed_objects}]). JS extracts
# session_id / session_type first to set up its decode context before
# materializing the observables (see js_dependencies/Protocol.js
# `register_ext(SESSION_CACHE_TAG, ...)`).
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::SessionCache)
    pack_extension!(io, SESSION_CACHE_TAG) do
        write(io, MsgPack.magic_byte_min(MsgPack.ArrayFixFormat) | UInt8(3))  # fix-array(3)
        pack(io, x.session_id)
        pack(io, x.session_type)
        pack_extension!(io, Int8(18)) do  # objects, wrapped to match Bonito's Vector{UInt8} ext
            pack(io, collect(values(x.objects)))
        end
    end
    return nothing
end

# Fallback: pack(::IOBuffer, ::SessionCache) — called when tests pack a
# SessionCache standalone (no enclosing Session). Wrap the io in a one-shot
# SessionIO so the stream-pack logic above applies uniformly.
function MsgPack.pack_type(io, ::MsgPack.ExtensionType, x::SessionCache)
    s = SessionIO()
    MsgPack.pack_type(s, MsgPack.ExtensionType(), x)
    write(io, PackedMessage(take!(s)))
    return nothing
end

MsgPack.msgpack_type(::Type{BinaryMessage}) = MsgPack.ExtensionType()
function MsgPack.to_msgpack(::MsgPack.ExtensionType, x::BinaryMessage)
    return MsgPack.Extension(SERIALIZED_MESSAGE_TAG, x.bytes)
end

MsgPack.msgpack_type(::Type{SerializedMessage}) = MsgPack.ExtensionType()

# Wire format: Extension(SERIALIZED_MESSAGE_TAG, msgpack array of 4 elements
# [session_id, session_status, Extension(18){packed_cache}, Extension(18){packed_data}]).
# JS pulls session info first to set up its decode context, then unpacks cache
# (so observables register) before data.

# Shared payload body. Assumes the caller has already opened the outer
# SERIALIZED_MESSAGE_TAG extension scope; we just write the 4-element array.
function write_serialized_message_payload!(io::SessionIO, x::SerializedMessage)
    write(io, MsgPack.magic_byte_min(MsgPack.ArrayFixFormat) | UInt8(4))  # fix-array(4)
    pack(io, x.cache.session_id)
    pack(io, x.cache.session_type)
    pack_extension!(io, Int8(18)) do  # cache, wrapped to match Bonito's Vector{UInt8} ext
        pack(io, x.cache)
    end
    pack_extension!(io, Int8(18)) do  # data, same wrapping
        pack(io, x.data)
    end
    return nothing
end

# Packing checks a SessionIO out of the tree's pool for this message; a re-entrant
# pack (e.g. a nested SerializedMessage) gets a different one, so it can't corrupt
# our stream — no per-IO lock or in_use guard needed.
function PackedMessage(x::SerializedMessage)
    s = acquire_pack_io!(x.pack_pool)
    try
        pack_extension!(s, SERIALIZED_MESSAGE_TAG) do
            write_serialized_message_payload!(s, x)
        end
        return PackedMessage(take!(s))
    finally
        release_pack_io!(x.pack_pool, s)
    end
end

Base.sizeof(message::PackedMessage) = sum(sizeof, message.pieces; init=0)

Base.write(io::IO, message::PackedMessage) = sum(piece -> write(io, piece), message.pieces; init=0)

function Base.Vector{UInt8}(message::PackedMessage)
    bytes = Vector{UInt8}(undef, sizeof(message))
    at = 1
    for piece in message.pieces
        GC.@preserve piece bytes unsafe_copyto!(pointer(bytes, at), Ptr{UInt8}(pointer(piece)), sizeof(piece))
        at += sizeof(piece)
    end
    return bytes
end

# Top-level entry: `io` is the IOBuffer MsgPack.pack(sm) handed us.
function MsgPack.pack_type(io::IOBuffer, ::MsgPack.ExtensionType, x::SerializedMessage)
    write(io, PackedMessage(x))
    return nothing
end

# Nested entry: `io` is a SessionIO already mid-stream (e.g. a Vector of
# SerializedMessages). Reuse it directly; don't touch `x.pack_pool`.
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::SerializedMessage)
    pack_extension!(io, SERIALIZED_MESSAGE_TAG) do
        write_serialized_message_payload!(io, x)
    end
    return nothing
end

# Within a message, the extensions that hold other values are packed into the
# message's own layers (the `to_msgpack` methods above pack them into bytes of their
# own), so that the arrays in them stay pieces of the message.
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::SerializedJSCode)
    pack_extension!(() -> pack(io, [x.interpolated_objects, x.source, x.julia_file]), io, JSCODE_TAG)
end
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::SerializedObservable)
    pack_extension!(() -> pack(io, [x.id, x.value]), io, OBSERVABLE_TAG)
end
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::Observable)
    pack_extension!(() -> pack(io, [x.id, x[]]), io, OBSERVABLE_TAG)
end
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::SerializedNode)
    pack_extension!(() -> pack(io, [x.tag, x.children, x.attributes]), io, DOM_NODE_TAG)
end
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::BinaryMessage)
    MsgPack.write_extension_header(io, sizeof(x.bytes), SERIALIZED_MESSAGE_TAG)
    real_unsafe_write(io, x.bytes)
    return nothing
end
function MsgPack.pack_type(io::SessionIO, ::MsgPack.ExtensionType, x::MsgPack.Extension)
    MsgPack.write_extension_header(io, sizeof(x.data), x.type)
    real_unsafe_write(io, x.data)
    return nothing
end


# The other side does the same (/frontend/common/MsgPack.js), and we decode it here:
function decode_extension_and_addbits(ext::MsgPack.Extension)
    if ext.type == 0x0d
        # the datetime type
        millisecs_since_1970_because_thats_how_computers_work = reinterpret(Int64, ext.data)[1]
        Dates.DateTime(1970) + Dates.Millisecond(millisecs_since_1970_because_thats_how_computers_work)
        # TODO? Dates.unix2datetime does exactly this ?? - DRAL
    else
        if OBSERVABLE_TAG == ext.type
            id_value = MsgPack.unpack(ext.data)
            return Observable(decode_extension_and_addbits(id_value[2]))
        elseif CACHE_KEY_TAG == ext.type
            key = MsgPack.unpack(ext.data)
            return CacheKey(key)
        elseif SESSION_CACHE_TAG == ext.type
            value = decode_extension_and_addbits(MsgPack.unpack(ext.data))
            return SessionCache(value...)
        elseif JSCODE_TAG == ext.type
            value = decode_extension_and_addbits(MsgPack.unpack(ext.data))
            # MsgPack.Extension(JSCODE_TAG, pack([x.interpolated_objects, x.source, x.julia_file]))
            return JSCode([JSString(value[2])], value[3])
        elseif DOM_NODE_TAG == ext.type
            tag, children, attributes = decode_extension_and_addbits(MsgPack.unpack(ext.data))
            return Hyperscript.Node{Hyperscript.HTMLSVG}(Hyperscript.DEFAULT_HTMLSVG_CONTEXT, tag, children, attributes)
        elseif ARRAY_TAG == ext.type
            data = MsgPack.unpack(ext.data)
            unpacked = decode_extension_and_addbits(data)
            return reshape(unpacked[2], map(Int, unpacked[1])...)
        else
            idx = Int(ext.type - 0x10)
            if checkbounds(Bool, JSTypedArrayEltypes, idx)
                ElType = JSTypedArrayEltypes[idx]
                return reinterpret(ElType, ext.data)
            else
                return ext
            end
        end
    end
end

function decode_extension_and_addbits(x::Dict)
    # we mutate the dictionary, that's fine in our use case and saves memory?
    for (k, v) in x
        x[k] = decode_extension_and_addbits(v)
    end
    x
end
decode_extension_and_addbits(x::Array) = map(decode_extension_and_addbits, x)

# We also convert everything (except the JS typed arrays) to 64 bit numbers, just to make it easier to work with.
decode_extension_and_addbits(x::T) where T <: Union{Signed,Unsigned} = Int64(x)
decode_extension_and_addbits(x::T) where T <: AbstractFloat = Float64(x)
decode_extension_and_addbits(x::Any) = x
