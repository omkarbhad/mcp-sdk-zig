//! Zig-level error set for the protocol runtime.
//!
//! These are the errors that surface from transport, framing, and the peer
//! loop. Wire-level JSON-RPC errors are a separate concept — see
//! `mcp-schema/error.zig`.

/// Errors reported to callers of the protocol runtime.
pub const McpError = error{
    /// Peer closed the transport cleanly.
    TransportClosed,
    /// Underlying I/O failed.
    TransportIo,
    /// A frame exceeded the configured maximum size.
    OversizedMessage,
    /// A frame was not valid UTF-8 / not valid JSON.
    MalformedJson,
    /// A frame was valid JSON but not a recognised JSON-RPC envelope.
    InvalidEnvelope,
    /// Peer sent a response for an id we did not register, or registered twice.
    UnknownResponseId,
    /// Operation failed because the runtime was shutting down.
    ShuttingDown,
    /// Allocation failure propagated from below.
    OutOfMemory,
};
