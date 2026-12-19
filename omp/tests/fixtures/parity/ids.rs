// Regenerate ids.json from this directory, in a checkout that still has the Rust tree
// (`3e03ad93` or earlier): rustc --edition 2021 ids.rs -o /tmp/ids && /tmp/ids > ids.json
// Rust reference outputs for the port's id fixtures. Functions copied verbatim from
// crates/pa-ai (utils_inner/hash.rs, openai_responses_shared.rs, openai_completions/convert.rs,
// anthropic/convert.rs).
#[path = "../../../../crates/pa-ai/src/utils_inner/hash.rs"]
mod hash;
use hash::short_hash;

fn normalize_id_part(part: &str) -> String {
    let sanitized: String = part.chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '_' }).collect();
    let mut normalized: String = sanitized.chars().take(64).collect();
    while normalized.ends_with('_') { normalized.pop(); }
    normalized
}
fn responses_normalize(id: &str, allowed: bool) -> String {
    if !allowed { return normalize_id_part(id); }
    if !id.contains('|') { return normalize_id_part(id); }
    let (call_id, item_id) = id.split_once('|').unwrap_or((id, ""));
    let normalized_call_id = normalize_id_part(call_id);
    let mut normalized_item_id = normalize_id_part(item_id);
    if !normalized_item_id.starts_with("fc_") { normalized_item_id = normalize_id_part(&format!("fc_{normalized_item_id}")); }
    format!("{normalized_call_id}|{normalized_item_id}")
}
fn chat_normalize(id: &str, provider: &str) -> String {
    if id.contains('|') {
        let call_id = id.split('|').next().unwrap_or("");
        call_id.chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '_' }).take(40).collect()
    } else if provider == "openai" { id.chars().take(40).collect() } else { id.to_string() }
}
fn anthropic_normalize(id: &str) -> String {
    id.chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '_' }).take(64).collect()
}
fn msg_id(signature_id: &str, msg_index: usize) -> String {
    if signature_id.is_empty() { format!("msg_{msg_index}") }
    else if signature_id.len() > 64 { format!("msg_{}", short_hash(signature_id)) }
    else { signature_id.to_string() }
}
fn q(s: &str) -> String { serde_like(s) }
fn serde_like(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() { match c { '"' => o.push_str("\\\""), '\\' => o.push_str("\\\\"), c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)), c => o.push(c) } }
    o.push('"'); o
}
fn main() {
    let inputs = ["", "abc", "call_123|item_456", "toolcall:0", "héllo 😀 wörld", "call_abc|fc_0123456789",
        "call.with.dots|rs_item", "toolu_01ABCdef-_xyz", "id with spaces/and:colons|fc_x__",
        "a_very_long_identifier_that_keeps_going_and_going_past_the_sixty_four_character_limit_ok",
        "msg_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123", "日本語|項目", "x|", "|y", "trail___|fc___"];
    println!("[");
    for (i, s) in inputs.iter().enumerate() {
        println!("  {{\"input\": {}, \"short_hash\": {}, \"responses_openai\": {}, \"responses_other\": {}, \"chat_openai\": {}, \"chat_other\": {}, \"anthropic\": {}, \"message_id\": {}}}{}",
            q(s), q(&short_hash(s)), q(&responses_normalize(s, true)), q(&responses_normalize(s, false)),
            q(&chat_normalize(s, "openai")), q(&chat_normalize(s, "deepseek")), q(&anthropic_normalize(s)), q(&msg_id(s, 7)),
            if i + 1 < inputs.len() { "," } else { "" });
    }
    println!("]");
}
