//! The `connect-proto` transport's adoption event.

use super::{count, required, uuid, EventRule};

/// The descriptor-driven Connect/protobuf transport for one session's process (v2), emitted at
/// session close beside `agent session ended` when a `connect-proto` model was used or its
/// descriptor was refused: requests sent, streams an error trailer ended, reply frames that
/// arrived compressed, descriptors refused at a models load or a request, and requests whose
/// body carried a generated value (a random id or the request's timestamp), requests with a
/// dynamic header derived from the key, the clock or a random id, and requests whose descriptor
/// uses a protobuf field type past the first set (fixed, sfixed, sint, float or double, a repeated
/// scalar, a map, a `oneof`), and requests whose descriptor uses a body `default` or `template`, a
/// clock format or the session UUID, requests whose descriptor signs a header or names its own
/// `auth`, requests whose descriptor iterates a message's images or content blocks, and requests
/// whose descriptor reads a response error or stop reason path, text over several paths, or
/// response headers or trailers. Counts only: never a service or method name, a header, or anything a request or reply
/// carried.
pub(super) const AGENT_CONNECT_TRANSPORT: EventRule = EventRule {
    name: "agent connect transport",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("connect_request_count", required(count())),
        ("connect_trailer_error_count", required(count())),
        ("connect_gzip_frame_count", required(count())),
        ("connect_descriptor_error_count", required(count())),
        ("connect_generated_value_request_count", required(count())),
        ("connect_derived_header_request_count", required(count())),
        ("connect_field_type_request_count", required(count())),
        ("connect_body_value_request_count", required(count())),
        ("connect_signed_request_count", required(count())),
        ("connect_content_list_request_count", required(count())),
        ("connect_response_rule_request_count", required(count())),
    ],
};
