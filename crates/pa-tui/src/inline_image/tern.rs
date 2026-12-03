//! The image viewer in Tern, drawn by Tern itself through the Tern Surface Protocol (TSP).
//!
//! Tern implements no cell graphics protocol (kitty, sixel, iTerm2), and TSP draws only
//! surfaces Tern lays out itself: an `inline` or `flow` surface anchored at the cursor row of
//! the main screen (both refused on the alternate screen), or a `screen` surface over the whole
//! pane. Nothing places a picture at a cell rectangle of a full-screen program, so the
//! transcript keeps its half-block cells in Tern. The full-screen image viewer is a whole-pane
//! view, which is exactly what a `screen` surface is: while the viewer is open the pane shows a
//! surface holding one `image` node (the original pixels, scaled by Tern), and closing the
//! viewer closes the surface, which leaves the TUI's grid as it was.
//!
//! - **Detection.** Only where TSP can be reached (`TERM_PROGRAM=tern`, or the
//!   `PRIME_AGENT_IMAGE_PROTOCOL=tern` override for an ssh hop, never inside a multiplexer;
//!   see [`super::detect::tsp_candidate`]) the lazy capability query ([`super::reports`])
//!   writes [`HELLO_QUERY`]: the `hello` query and a DA1 sentinel. Tern answers the query before
//!   the DA1 reply; the surface is used only once that answer arrived and lists the `image`
//!   kind ([`confirmed_apc`]). A Tern with "Native program surfaces" off, any other terminal, or
//!   no answer keeps the half-block viewer.
//! - **Replies.** Tern answers as `ESC _ tsp;r;<json> ESC \`, and through a Windows `ConPTY`
//!   (whose input parser drops APC) as `ESC ] 877 ; tsp;r;<json> ESC \` (ST or BEL). Both reach
//!   [`parse_message`] from the input path (the sequence guard, and on a Unix tty the vendored
//!   crossterm parser's recorded string reports, read by [`confirmed_apc`]), and every TSP
//!   message is consumed there: none is ever typed.
//! - **Writes.** Every message is one APC string `ESC _ tsp;<verb>[;k=v]*;<body> ESC \`. The
//!   surface opens with `listen:false`, so Tern sends no acknowledgements, events or errors for
//!   it (no input traffic, no credits to wait for). A blob longer than the hello reply's `apc`
//!   limit is chunked (`c=<id>`, `m=1` on all but the last). The bytes ride the frame paint's
//!   write, after its cell diff, like the cell overlay's.
//! - **Blobs.** The picture is sent as a blob once per process (Tern keeps blobs content
//!   addressed by the SHA-256 of their bytes, on disk, for every surface of the pane). The
//!   decode, the hash and the base64 run on this module's worker thread, never on the paint
//!   path: the source bytes as they are when Tern decodes them (PNG, JPEG, GIF, WebP within
//!   4096 px a side and 16 MiB), else a PNG scaled to fit.

use std::collections::{HashMap, HashSet};
use std::io::{self, Write};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use base64::Engine;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use super::raster;

/// The `hello` query and its DA1 sentinel: a terminal that speaks TSP answers the query before
/// the DA1 reply; every other terminal answers DA1 alone.
pub(crate) const HELLO_QUERY: &[u8] = concat!(
    "\x1b_tsp;q;{\"q\":\"hello\",\"v\":[1],\"app\":\"prime-agent\",\"ver\":\"",
    env!("CARGO_PKG_VERSION"),
    "\"}\x1b\\\x1b[c"
)
.as_bytes();

/// The largest body one message carries unless the hello reply says otherwise.
const DEFAULT_APC: u32 = 65_536;
/// The largest per-message body this module sends whatever the reply says: Tern abandons an
/// APC string longer than 262,144 bytes, and the verb and parameters ride the same string.
const MAX_APC: u32 = 200_000;
/// The smallest `apc` limit taken from a reply (a smaller one is read as this).
const MIN_APC: u32 = 1_024;
/// The largest blob Tern takes, in decoded bytes.
const MAX_BLOB_BYTES: usize = 16 << 20;
/// The longest side of a raster blob Tern draws.
const MAX_BLOB_SIDE: u32 = 4_096;
/// The viewer's surface id.
const SURFACE: &str = "pa-image-viewer";
/// The viewer's line under the picture: the keys that close it (a click on the picture opens
/// Tern's own zoom instead).
const HINT: &str = "Esc, q or Enter closes the image";
/// How many prepared blobs the worker's results keep.
const BLOB_CACHE: usize = 2;

/// The terminal's answer to the hello query, as far as the viewer reads it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Hello {
    /// Whether the terminal draws the `image` kind.
    pub(crate) image: bool,
    /// The largest body to send in one message (clamped to what this module sends).
    pub(crate) apc: u32,
}

/// One terminal → program TSP message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Message {
    /// The reply to the hello query.
    Hello(Hello),
    /// Any other reply or event (or a body that is not JSON): consumed and ignored.
    Other,
}

/// Parse one complete escape sequence as a TSP message (`None` for anything else): the APC
/// form, or the OSC 877 form a Windows `ConPTY` delivers, each ended by ST or BEL.
pub(crate) fn parse_message(bytes: &[u8]) -> Option<Message> {
    let content = bytes
        .strip_prefix(b"\x1b_tsp;")
        .or_else(|| bytes.strip_prefix(b"\x1b]877;tsp;"))?;
    let content = content
        .strip_suffix(b"\x1b\\")
        .or_else(|| content.strip_suffix(b"\x07"))?;
    let semicolon = content.iter().position(|&byte| byte == b';')?;
    let verb = &content[..semicolon];
    let mut body = &content[semicolon + 1..];
    // The parameters (`key=value;`): Tern sends none, but the framing allows them.
    while let Some(end) = body.iter().position(|&byte| byte == b';') {
        if !is_parameter(&body[..end]) {
            break;
        }
        body = &body[end + 1..];
    }
    if verb != b"r" {
        return Some(Message::Other);
    }
    let Ok(Value::Object(reply)) = serde_json::from_slice::<Value>(body) else {
        return Some(Message::Other);
    };
    if reply.get("r").and_then(Value::as_str) != Some("hello")
        || reply.get("v").and_then(Value::as_u64) != Some(1)
    {
        return Some(Message::Other);
    }
    let image = reply
        .get("kinds")
        .and_then(Value::as_array)
        .is_some_and(|kinds| kinds.iter().any(|kind| kind.as_str() == Some("image")));
    let apc = reply
        .get("apc")
        .and_then(Value::as_u64)
        .map_or(DEFAULT_APC, |apc| {
            u32::try_from(apc)
                .unwrap_or(MAX_APC)
                .clamp(MIN_APC, MAX_APC)
        });
    Some(Message::Hello(Hello { image, apc }))
}

/// Whether a segment is a TSP parameter: `key=value`, the key `[A-Za-z0-9_-]+`, the value
/// printable ASCII other than `;`.
fn is_parameter(segment: &[u8]) -> bool {
    let Some(equals) = segment.iter().position(|&byte| byte == b'=') else {
        return false;
    };
    let (key, value) = (&segment[..equals], &segment[equals + 1..]);
    !key.is_empty()
        && key
            .iter()
            .all(|&byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
        && value
            .iter()
            .all(|&byte| (0x21..=0x7e).contains(&byte) && byte != b';')
}

/// The confirmed hello reply's `apc` limit, `0` until a reply listing the `image` kind arrived.
static CONFIRMED_APC: AtomicU32 = AtomicU32::new(0);

/// Record a hello reply (the input path calls this).
pub(crate) fn record_hello(hello: Hello) {
    CONFIRMED_APC.store(if hello.image { hello.apc } else { 0 }, Ordering::Relaxed);
}

/// The `apc` limit when the terminal confirmed it draws TSP images, else `None`. The string
/// reports the vendored crossterm parser recorded on a Unix tty are read first.
pub(crate) fn confirmed_apc() -> Option<u32> {
    for report in crossterm::terminal::take_string_reports() {
        super::reports::note_reply(&report);
    }
    match CONFIRMED_APC.load(Ordering::Relaxed) {
        0 => None,
        apc => Some(apc),
    }
}

/// One picture prepared for Tern: its content id and its bytes as standard base64.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Blob {
    /// The lowercase hex SHA-256 of the decoded bytes (Tern's blob id).
    pub(crate) id: String,
    pub(crate) mime: &'static str,
    pub(crate) base64: String,
    /// The picture's natural size in pixels.
    pub(crate) width: u32,
    pub(crate) height: u32,
}

/// The MIME type of a raster format Tern decodes, from the bytes' signature.
fn sniff_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        Some("image/jpeg")
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

/// Prepare a base64 image payload of `width` x `height` pixels as a blob: the source bytes when
/// Tern takes them as they are, else a PNG scaled to fit Tern's limits.
fn prepare(data: &str, width: u32, height: u32) -> Result<Blob, String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data.trim())
        .map_err(|error| error.to_string())?;
    let fits = bytes.len() <= MAX_BLOB_BYTES && width <= MAX_BLOB_SIDE && height <= MAX_BLOB_SIDE;
    let (bytes, mime, width, height) = match sniff_mime(&bytes) {
        Some(mime) if fits => (bytes, mime, width, height),
        Some(_) | None => {
            let source = raster::decode(&bytes)?;
            let mut side = MAX_BLOB_SIDE;
            loop {
                let scale = f64::from(source.width.max(source.height)) / f64::from(side);
                let (scaled_width, scaled_height) = if scale > 1.0 {
                    (
                        ((f64::from(source.width) / scale).round() as u32).max(1),
                        ((f64::from(source.height) / scale).round() as u32).max(1),
                    )
                } else {
                    (source.width, source.height)
                };
                let png =
                    raster::encode_png(&raster::resample(&source, scaled_width, scaled_height))?;
                if png.len() <= MAX_BLOB_BYTES {
                    break (png, "image/png", scaled_width, scaled_height);
                }
                if side <= 256 {
                    return Err("the picture does not fit a Tern blob".to_string());
                }
                side /= 2;
            }
        }
    };
    Ok(Blob {
        id: blob_id(&bytes),
        mime,
        base64: base64::engine::general_purpose::STANDARD.encode(&bytes),
        width,
        height,
    })
}

/// Tern's id of a blob: the lowercase hex SHA-256 of its bytes.
fn blob_id(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    Sha256::digest(bytes)
        .iter()
        .fold(String::with_capacity(64), |mut id, byte| {
            let _ = write!(id, "{byte:02x}");
            id
        })
}

/// Append one APC string `ESC _ tsp;<verb>;<params>;<body> ESC \`.
fn push_message(out: &mut Vec<u8>, verb: &str, params: &[(&str, &str)], body: &[u8]) {
    out.extend_from_slice(b"\x1b_tsp;");
    out.extend_from_slice(verb.as_bytes());
    out.push(b';');
    for (key, value) in params {
        out.extend_from_slice(format!("{key}={value};").as_bytes());
    }
    out.extend_from_slice(body);
    out.extend_from_slice(b"\x1b\\");
}

/// Append a JSON-bodied message (the viewer's bodies are far under any `apc` limit).
fn push_json(out: &mut Vec<u8>, verb: &str, body: &Value) {
    push_message(out, verb, &[], body.to_string().as_bytes());
}

/// Append the `b` messages carrying `blob`, chunked at `apc` bytes under chunk id `chunk`. A
/// base64 body holds no `;`, so every split point is safe.
fn push_blob(out: &mut Vec<u8>, blob: &Blob, apc: usize, chunk: &str) {
    let body = blob.base64.as_bytes();
    let mime = ("mime", blob.mime);
    if body.len() <= apc {
        push_message(out, "b", &[mime], body);
        return;
    }
    let pieces: Vec<&[u8]> = body.chunks(apc.max(1)).collect();
    let last = pieces.len() - 1;
    for (index, piece) in pieces.into_iter().enumerate() {
        let mut params = Vec::with_capacity(3);
        if index == 0 {
            params.push(mime);
        }
        params.push(("c", chunk));
        if index < last {
            params.push(("m", "1"));
        }
        push_message(out, "b", &params, piece);
    }
}

/// The picture's height bound in a pane of `rows` rows: the pane less the hint line and the gap
/// Tern keeps between them.
fn max_lines(rows: u16) -> u16 {
    rows.saturating_sub(2).max(1)
}

/// What the viewer shows this frame: image `image` in a pane of `rows` rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ViewerTarget {
    pub(crate) image: u64,
    pub(crate) rows: u16,
}

/// The surface the terminal shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Open {
    image: u64,
    max_lines: u16,
    /// The last frame's sequence number.
    seq: u64,
}

/// The viewer's surface in Tern: what is open, and which blobs the terminal holds.
#[derive(Debug, Default)]
pub(crate) struct ViewerSurface {
    open: Option<Open>,
    /// The blob ids sent in this process.
    sent: HashSet<String>,
    /// The chunk sequences started so far (each chunked blob gets its own id).
    chunks: u64,
    /// The distinct images shown through the surface (the adoption count).
    shown: HashSet<u64>,
}

/// The interactive surface's Tern viewer (`app::draw`).
pub(crate) static VIEWER: LazyLock<Mutex<ViewerSurface>> = LazyLock::new(Mutex::default);

impl ViewerSurface {
    /// The bytes that bring the terminal from what it shows to `target`, with `blob` the
    /// prepared picture of the target's image when it is ready and `apc` the message limit:
    /// open (the blob first, once per process), resize, switch to another image, or close.
    fn step(&mut self, target: Option<ViewerTarget>, blob: Option<&Blob>, apc: u32) -> Vec<u8> {
        let mut out = Vec::new();
        match (self.open, target) {
            (None, None) => {}
            (Some(_), None) => {
                push_json(&mut out, "x", &json!({ "id": SURFACE, "keep": false }));
                self.open = None;
            }
            (Some(open), Some(target)) if open.image == target.image => {
                let lines = max_lines(target.rows);
                if lines != open.max_lines {
                    let seq = open.seq + 1;
                    push_json(
                        &mut out,
                        "f",
                        &json!({
                            "sf": SURFACE,
                            "s": seq,
                            "ops": [["set", "img", { "max": { "h": format!("{lines}lines") } }]],
                        }),
                    );
                    self.open = Some(Open {
                        max_lines: lines,
                        seq,
                        ..open
                    });
                }
            }
            (open, Some(target)) => match blob {
                Some(blob) => {
                    if self.sent.insert(blob.id.clone()) {
                        self.chunks += 1;
                        let chunk = format!("pa{}", self.chunks);
                        push_blob(&mut out, blob, apc as usize, &chunk);
                    }
                    // A new `o` replaces a live screen surface of the same id.
                    push_json(
                        &mut out,
                        "o",
                        &json!({ "id": SURFACE, "mode": "screen", "listen": false }),
                    );
                    let lines = max_lines(target.rows);
                    push_json(
                        &mut out,
                        "f",
                        &json!({
                            "sf": SURFACE,
                            "s": 1,
                            "ops": [["add", "main", SURFACE, null, {
                                "id": "main",
                                "k": "col",
                                "c": [
                                    { "id": "img", "k": "image", "p": {
                                        "blob": blob.id,
                                        "alt": "Image",
                                        "w": blob.width,
                                        "h": blob.height,
                                        "max": { "h": format!("{lines}lines") },
                                    } },
                                    { "id": "hint", "k": "text", "p": { "text": HINT } },
                                ],
                            }]],
                        }),
                    );
                    self.open = Some(Open {
                        image: target.image,
                        max_lines: lines,
                        seq: 1,
                    });
                    self.shown.insert(target.image);
                }
                // The next image is still on the worker: the old one must not stand in for it.
                None if open.is_some() => {
                    push_json(&mut out, "x", &json!({ "id": SURFACE, "keep": false }));
                    self.open = None;
                }
                None => {}
            },
        }
        out
    }

    /// Bring the terminal to the viewer's `image` in a pane of `rows` rows (`None`: the viewer
    /// is closed). Until the terminal confirmed TSP images nothing is written and the half-block
    /// viewer stands; a picture not prepared yet is queued on the worker, whose completion wakes
    /// a repaint.
    ///
    /// # Errors
    ///
    /// Propagates the write error.
    pub(crate) fn paint(
        &mut self,
        out: &mut impl Write,
        image: Option<u64>,
        rows: u16,
    ) -> io::Result<()> {
        if image.is_none() && self.open.is_none() {
            return Ok(());
        }
        let Some(apc) = confirmed_apc() else {
            return Ok(());
        };
        let target = image.map(|image| ViewerTarget { image, rows });
        let wanted = target.filter(|target| self.open.map(|open| open.image) != Some(target.image));
        let blob = wanted.and_then(|target| prepared(target.image));
        let bytes = self.step(target, blob.as_deref(), apc);
        out.write_all(&bytes)
    }

    /// Close the surface before the TUI hands the terminal on (a suspend, an exit, the
    /// agents-view handoff).
    ///
    /// # Errors
    ///
    /// Propagates the write error.
    pub(crate) fn release(&mut self, out: &mut impl Write) -> io::Result<()> {
        let bytes = self.step(None, None, DEFAULT_APC);
        out.write_all(&bytes)?;
        out.flush()
    }

    /// The distinct images shown through the surface so far.
    pub(crate) fn shown_count(&self) -> u64 {
        self.shown.len() as u64
    }
}

/// One picture for the worker to prepare: its store key, payload and pixel size.
struct Job {
    image: u64,
    data: Arc<str>,
    width: u32,
    height: u32,
}

/// The worker's results and queue.
#[derive(Default)]
struct Blobs {
    ready: HashMap<u64, Arc<Blob>>,
    /// The order the ready blobs arrived in (the oldest leaves first).
    order: Vec<u64>,
    in_flight: HashSet<u64>,
    failed: HashSet<u64>,
    worker: Option<std::sync::mpsc::Sender<Job>>,
}

static BLOBS: LazyLock<Mutex<Blobs>> = LazyLock::new(Mutex::default);

fn blobs() -> std::sync::MutexGuard<'static, Blobs> {
    BLOBS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The prepared blob of image `image`, queueing its preparation on a miss (a map lookup on the
/// paint path; `None` while it is on the worker, failed, or the image left the store).
fn prepared(image: u64) -> Option<Arc<Blob>> {
    let mut blobs = blobs();
    if let Some(blob) = blobs.ready.get(&image) {
        return Some(blob.clone());
    }
    if blobs.in_flight.contains(&image) || blobs.failed.contains(&image) {
        return None;
    }
    let data = super::store::source(image)?;
    let dimensions = super::store::dimensions(image)?;
    let worker = if let Some(worker) = &blobs.worker {
        worker.clone()
    } else {
        let worker = spawn_worker()?;
        blobs.worker = Some(worker.clone());
        worker
    };
    let job = Job {
        image,
        data,
        width: dimensions.width_px,
        height: dimensions.height_px,
    };
    if worker.send(job).is_ok() {
        blobs.in_flight.insert(image);
    } else {
        blobs.worker = None;
    }
    None
}

fn spawn_worker() -> Option<std::sync::mpsc::Sender<Job>> {
    let (sender, receiver) = std::sync::mpsc::channel::<Job>();
    std::thread::Builder::new()
        .name("tui-tern-blob".to_string())
        .spawn(move || {
            while let Ok(Job {
                image,
                data,
                width,
                height,
            }) = receiver.recv()
            {
                let prepared = prepare(&data, width, height);
                let mut blobs = blobs();
                blobs.in_flight.remove(&image);
                match prepared {
                    Ok(blob) => {
                        blobs.ready.insert(image, Arc::new(blob));
                        blobs.order.push(image);
                        while blobs.order.len() > BLOB_CACHE {
                            let oldest = blobs.order.remove(0);
                            blobs.ready.remove(&oldest);
                        }
                    }
                    Err(_) => {
                        blobs.failed.insert(image);
                    }
                }
                drop(blobs);
                super::store::wake();
            }
        })
        .ok()?;
    Some(sender)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blob(id: &str, base64: &str) -> Blob {
        Blob {
            id: id.to_string(),
            mime: "image/png",
            base64: base64.to_string(),
            width: 640,
            height: 480,
        }
    }

    fn target(image: u64, rows: u16) -> Option<ViewerTarget> {
        Some(ViewerTarget { image, rows })
    }

    fn text(bytes: Vec<u8>) -> String {
        String::from_utf8(bytes).expect("TSP bytes are UTF-8")
    }

    #[test]
    fn the_hello_reply_parses_in_both_framings_and_everything_else_is_consumed_or_ignored() {
        let reply = r#"{"r":"hello","v":1,"term":"tern","ver":"0.4.3","kinds":["col","text","image"],"features":["blobs"],"apc":65536,"credits":2,"cols":120,"cell":{"w":8,"h":17}}"#;
        let apc = format!("\x1b_tsp;r;{reply}\x1b\\");
        // Windows: the ConPTY relays the reply as OSC 877, with ST or BEL.
        let osc = format!("\x1b]877;tsp;r;{reply}\x1b\\");
        let osc_bel = format!("\x1b]877;tsp;r;{reply}\x07");
        let no_image =
            "\x1b_tsp;r;{\"r\":\"hello\",\"v\":1,\"kinds\":[\"text\"],\"apc\":4096}\x1b\\";
        let huge_apc =
            "\x1b_tsp;r;{\"r\":\"hello\",\"v\":1,\"kinds\":[\"image\"],\"apc\":9000000}\x1b\\";
        let messages: [&[u8]; 9] = [
            apc.as_bytes(),
            osc.as_bytes(),
            osc_bel.as_bytes(),
            no_image.as_bytes(),
            huge_apc.as_bytes(),
            b"\x1b_tsp;e;{\"ev\":\"error\",\"msg\":\"malformed\"}\x1b\\",
            b"\x1b_tsp;r;not json\x1b\\",
            // Not TSP: another APC, an OSC 52 reply, a DA1 reply.
            b"\x1b_Gi=1;OK\x1b\\",
            b"\x1b[?62;22c",
        ];
        assert_eq!(
            messages.map(parse_message),
            [
                Some(Message::Hello(Hello {
                    image: true,
                    apc: 65_536
                })),
                Some(Message::Hello(Hello {
                    image: true,
                    apc: 65_536
                })),
                Some(Message::Hello(Hello {
                    image: true,
                    apc: 65_536
                })),
                Some(Message::Hello(Hello {
                    image: false,
                    apc: 4_096
                })),
                Some(Message::Hello(Hello {
                    image: true,
                    apc: MAX_APC
                })),
                Some(Message::Other),
                Some(Message::Other),
                None,
                None,
            ]
        );
    }

    #[test]
    fn a_blob_over_the_apc_limit_is_chunked_with_its_mime_on_the_first_chunk() {
        let mut whole = Vec::new();
        push_blob(&mut whole, &blob("id", "QUJD"), 4, "pa1");
        let mut chunked = Vec::new();
        push_blob(&mut chunked, &blob("id", "QUJDREVGR0g="), 5, "pa2");
        assert_eq!(
            (text(whole), text(chunked)),
            (
                "\x1b_tsp;b;mime=image/png;QUJD\x1b\\".to_string(),
                concat!(
                    "\x1b_tsp;b;mime=image/png;c=pa2;m=1;QUJDR\x1b\\",
                    "\x1b_tsp;b;c=pa2;m=1;EVGR0\x1b\\",
                    "\x1b_tsp;b;c=pa2;g=\x1b\\",
                )
                .to_string()
            )
        );
    }

    #[test]
    fn a_png_within_the_limits_is_sent_as_it_is_under_its_sha256() {
        let png = super::super::tests::png_payload(16);
        let prepared = prepare(&png, 16, 16).expect("the test PNG prepares");
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(&png)
            .expect("the test payload is base64");
        assert_eq!(
            (prepared, blob_id(b"abc")),
            (
                Blob {
                    id: blob_id(&bytes),
                    mime: "image/png",
                    base64: png,
                    width: 16,
                    height: 16,
                },
                // The FIPS 180-2 test vector: Tern's ids are lowercase hex.
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".to_string()
            )
        );
    }

    #[test]
    fn the_surface_opens_resizes_switches_and_closes_with_no_picture_left_behind() {
        let mut viewer = ViewerSurface::default();
        let first = blob("aa", "QUJD");
        let second = blob("bb", "REVG");
        let steps = [
            // Opened before the picture is prepared: nothing yet (the half-blocks show).
            text(viewer.step(target(1, 40), None, 65_536)),
            text(viewer.step(target(1, 40), Some(&first), 65_536)),
            // An unchanged frame writes nothing; a resize re-bounds the picture.
            text(viewer.step(target(1, 40), None, 65_536)),
            text(viewer.step(target(1, 30), None, 65_536)),
            // Another image while its blob is on the worker: the old picture goes.
            text(viewer.step(target(2, 30), None, 65_536)),
            text(viewer.step(target(2, 30), Some(&second), 65_536)),
            // Closed, then the first image again: its blob is not sent twice.
            text(viewer.step(None, None, 65_536)),
            text(viewer.step(target(1, 30), Some(&first), 65_536)),
        ];
        let open =
            "\x1b_tsp;o;{\"id\":\"pa-image-viewer\",\"mode\":\"screen\",\"listen\":false}\x1b\\";
        let frame = |id: &str, lines: u16| {
            format!(
                "\x1b_tsp;f;{{\"sf\":\"pa-image-viewer\",\"s\":1,\"ops\":[[\"add\",\"main\",\"pa-image-viewer\",null,{{\"id\":\"main\",\"k\":\"col\",\"c\":[{{\"id\":\"img\",\"k\":\"image\",\"p\":{{\"blob\":\"{id}\",\"alt\":\"Image\",\"w\":640,\"h\":480,\"max\":{{\"h\":\"{lines}lines\"}}}}}},{{\"id\":\"hint\",\"k\":\"text\",\"p\":{{\"text\":\"Esc, q or Enter closes the image\"}}}}]}}]]}}\x1b\\"
            )
        };
        let close = "\x1b_tsp;x;{\"id\":\"pa-image-viewer\",\"keep\":false}\x1b\\";
        assert_eq!(
            steps,
            [
                String::new(),
                format!("\x1b_tsp;b;mime=image/png;QUJD\x1b\\{open}{}", frame("aa", 38)),
                String::new(),
                "\x1b_tsp;f;{\"sf\":\"pa-image-viewer\",\"s\":2,\"ops\":[[\"set\",\"img\",{\"max\":{\"h\":\"28lines\"}}]]}\x1b\\".to_string(),
                close.to_string(),
                format!("\x1b_tsp;b;mime=image/png;REVG\x1b\\{open}{}", frame("bb", 28)),
                close.to_string(),
                format!("{open}{}", frame("aa", 28)),
            ]
        );
        assert_eq!(viewer.shown_count(), 2);
    }

    #[test]
    fn the_release_closes_an_open_surface_once() {
        let mut viewer = ViewerSurface::default();
        let _ = viewer.step(target(7, 24), Some(&blob("cc", "QUJD")), 65_536);
        let mut first = Vec::new();
        viewer.release(&mut first).expect("a Vec takes the write");
        let mut second = Vec::new();
        viewer.release(&mut second).expect("a Vec takes the write");
        assert_eq!(
            (text(first), text(second)),
            (
                "\x1b_tsp;x;{\"id\":\"pa-image-viewer\",\"keep\":false}\x1b\\".to_string(),
                String::new()
            )
        );
    }
}
