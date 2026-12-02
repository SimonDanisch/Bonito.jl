include("types.jl")
include("msgpack.jl")
include("caching.jl")
include("protocol.jl")

function SerializedMessage(session::Session, data)
    return @lock root_session(session).deletion_lock let
        ctx = SerializationContext(session)
        message_data = serialize_cached(ctx, data)
        return SerializedMessage(
            SessionCache(session, ctx.message_cache),
            message_data,
            session.compression_enabled,
            root_data(session).pack_pool,
        )
    end
end

function serialize_binary(sm::SerializedMessage)
    bytes = Vector{UInt8}(PackedMessage(sm))
    if sm.compression
        bytes = transcode(GzipCompressor, bytes)
    end
    return bytes
end

"""
    serialize_binary(connection::FrontendConnection, sm::SerializedMessage)

What `connection` is given to `write` for `sm`: its bytes, or a
[`PackedMessage`](@ref) for a connection that sends one as it is.
"""
serialize_binary(::FrontendConnection, sm::SerializedMessage) = serialize_binary(sm)

function BinaryMessage(session::Session, data)
    sm = SerializedMessage(session, data)
    return BinaryMessage(Vector{UInt8}(PackedMessage(sm)))
end

function serialize_binary(session::Session, msg::BinaryMessage)
    bytes = msg.bytes
    if session.compression_enabled
        bytes = transcode(GzipCompressor, bytes)
    end
    return bytes
end

function serialize_binary(session::Session, data)
    return serialize_binary(session, BinaryMessage(session, data))
end

function deserialize_binary(bytes::AbstractVector{UInt8}, compression_enabled::Bool=false)
    if compression_enabled
        bytes = transcode(GzipDecompressor, bytes)
    end
    return MsgPack.unpack(bytes)
    # return decode_extension_and_addbits()
end

function deserialize(msg::BinaryMessage)
    MsgPack.unpack(msg.bytes)
end

function serialize_string(session::Session, @nospecialize(obj))
    binary = serialize_binary(session, obj)
    return Base64.base64encode(binary)
end

function deserialize_string(b64str::String)
    bytes = Base64.base64decode(b64str)
    return deserialize_binary(bytes)
end
