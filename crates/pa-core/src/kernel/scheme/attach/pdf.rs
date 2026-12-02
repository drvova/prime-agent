//! PDF pages for `(attach-image "doc.pdf" #:pages ...)`: each page rendered
//! to a PNG by poppler's `pdftoppm`, its page count and sizes read by
//! `pdfinfo`, both found on the session's `PATH` (nothing is bundled; a
//! missing poppler is the call's error naming what to install). The PNGs go
//! through `attach-image`'s fitting like any image.
//!
//! The programs run in the session's environment, each in its own process
//! group (session on unix), killed when the cell stops, at [`TIMEOUT`], or
//! when the call is dropped. A page renders at [`DPI`], or lower when that
//! would exceed `attach-image`'s pixel limit, so a huge page never makes a
//! huge bitmap.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{anyhow, bail};
use serde_json::Value;

use crate::platform;
use crate::tools::tool_definition::AbortSignal;

/// What a PDF starts with.
pub(super) const SIGNATURE: &[u8] = b"%PDF-";
/// The most PDF pages one call attaches, over all its PDFs.
pub(super) const MAX_PAGES: usize = 10;
/// The resolution a page renders at.
const DPI: u32 = 150;
/// The longest one poppler program may run.
const TIMEOUT: Duration = Duration::from_secs(60);
const NO_POPPLER: &str = "attach-image: rendering PDF pages needs poppler's `pdftoppm` and \
`pdfinfo` on PATH, and they were not found; install poppler (Debian/Ubuntu: `sudo apt install \
poppler-utils`, Fedora: `sudo dnf install poppler-utils`, macOS: `brew install poppler`, Windows: \
`scoop install poppler`)";

/// The pages `#:pages` names, 1-based, in the order asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::kernel::scheme) struct Pages(pub(super) Vec<u32>);

impl Pages {
    /// The pages of `#:pages`, as the cell passed it: a page number, a list
    /// of them, or a string of numbers and ranges (`"2-5"`, `"1,3,7-9"`).
    ///
    /// # Errors
    ///
    /// Not one of those, a page below 1, a range that runs backwards, or
    /// more than [`MAX_PAGES`] pages.
    pub(in crate::kernel::scheme) fn parse(value: &Value) -> anyhow::Result<Option<Self>> {
        let wrong = || {
            anyhow!(
                "attach-image: #:pages takes a page number, a list of them, or a string of \
                 numbers and ranges such as \"2-5\" or \"1,3,7-9\"; pages count from 1"
            )
        };
        let too_many = |count: u64| {
            anyhow!(
                "attach-image: #:pages asks for {count} pages; one call attaches at most \
                 {MAX_PAGES} PDF pages, so ask for the rest in another call"
            )
        };
        let page = |value: &Value| {
            value
                .as_u64()
                .and_then(|number| u32::try_from(number).ok())
                .filter(|number| *number >= 1)
                .ok_or_else(wrong)
        };
        let pages = match value {
            Value::Null | Value::Bool(false) => return Ok(None),
            Value::Number(_) => vec![page(value)?],
            Value::Array(items) => items.iter().map(page).collect::<anyhow::Result<_>>()?,
            Value::String(text) => {
                let mut pages = Vec::new();
                for part in text.split(',') {
                    let number = |text: &str| {
                        text.trim()
                            .parse::<u32>()
                            .ok()
                            .filter(|number| *number >= 1)
                            .ok_or_else(wrong)
                    };
                    let (first, last) = match part.split_once('-') {
                        Some((first, last)) => (number(first)?, number(last)?),
                        None => (number(part)?, number(part)?),
                    };
                    if last < first {
                        return Err(wrong());
                    }
                    let count = pages.len() as u64 + u64::from(last - first) + 1;
                    if count > MAX_PAGES as u64 {
                        return Err(too_many(count));
                    }
                    pages.extend(first..=last);
                }
                pages
            }
            Value::Bool(true) | Value::Object(_) => return Err(wrong()),
        };
        if pages.is_empty() {
            return Err(wrong());
        }
        if pages.len() > MAX_PAGES {
            return Err(too_many(pages.len() as u64));
        }
        Ok(Some(Pages(pages)))
    }
}

/// One rendered page.
pub(super) struct Page {
    pub(super) number: u32,
    /// How many pages the PDF has.
    pub(super) of: u32,
    pub(super) dpi: u32,
    pub(super) png: Vec<u8>,
}

/// Render `pages` of the PDF at `file` (`shown` as the cell named it), each
/// at most `max_pixels`, stopping when `signal` is cancelled.
///
/// # Errors
///
/// poppler is not on PATH, the PDF cannot be read (damaged, or encrypted
/// with a password), a page is past its last, or the cell stopped.
pub(super) fn render(
    file: &Path,
    shown: &str,
    pages: &Pages,
    max_pixels: u64,
    signal: &AbortSignal,
    runtime: &tokio::runtime::Handle,
) -> anyhow::Result<Vec<Page>> {
    let last = pages.0.iter().copied().max().unwrap_or(1);
    let info = poppler(
        "pdfinfo",
        &[
            "-f".into(),
            "1".into(),
            "-l".into(),
            last.to_string().into(),
            file.into(),
        ],
        shown,
        signal,
        runtime,
    )?;
    let info = String::from_utf8_lossy(&info);
    let count = info
        .lines()
        .find_map(|line| line.strip_prefix("Pages:"))
        .and_then(|count| count.trim().parse::<u32>().ok())
        .ok_or_else(|| anyhow!("attach-image: {shown} is a PDF whose page count is unreadable"))?;
    // `Page    2 size:  612 x 792 pts (letter)`, in points (1/72 inch).
    let size = |number: u32| {
        info.lines().find_map(|line| {
            let rest = line.strip_prefix("Page")?;
            let (page, size) = rest.split_once("size:")?;
            if page.trim().parse::<u32>().ok()? != number {
                return None;
            }
            let mut sides = size.split_whitespace();
            let width = sides.next()?.parse::<f64>().ok()?;
            sides.next().filter(|times| *times == "x")?;
            let height = sides.next()?.parse::<f64>().ok()?;
            Some((width, height))
        })
    };
    let mut rendered = Vec::with_capacity(pages.0.len());
    for &number in &pages.0 {
        if number > count {
            bail!(
                "attach-image: {shown} has {count} page(s); #:pages asks for page {number}. \
                 Pages count from 1."
            );
        }
        // At DPI, or at the resolution that keeps the page within max_pixels.
        let dpi = match size(number) {
            Some((width, height)) if width > 0.0 && height > 0.0 => {
                let square_inches = width / 72.0 * (height / 72.0);
                let fitting = (max_pixels as f64 / square_inches).sqrt().floor();
                (fitting.min(f64::from(DPI)) as u32).max(1)
            }
            Some(_) | None => DPI,
        };
        let png = poppler(
            "pdftoppm",
            &[
                "-png".into(),
                "-singlefile".into(),
                "-r".into(),
                dpi.to_string().into(),
                "-f".into(),
                number.to_string().into(),
                "-l".into(),
                number.to_string().into(),
                file.into(),
            ],
            shown,
            signal,
            runtime,
        )?;
        rendered.push(Page {
            number,
            of: count,
            dpi,
            png,
        });
    }
    Ok(rendered)
}

/// Run poppler's `program` with `arguments` on `shown`, its standard output.
fn poppler(
    program: &str,
    arguments: &[std::ffi::OsString],
    shown: &str,
    signal: &AbortSignal,
    runtime: &tokio::runtime::Handle,
) -> anyhow::Result<Vec<u8>> {
    let found = platform::process::find_program(program).ok_or_else(|| anyhow!(NO_POPPLER))?;
    let mut command = pa_types::session_scope::tokio_command(found);
    command
        .args(arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    platform::process::set_new_session(command.as_std_mut());
    #[cfg(not(unix))]
    {
        platform::set_new_process_group(command.as_std_mut());
        platform::set_no_window(command.as_std_mut());
    }
    let child = command
        .spawn()
        .map_err(|error| anyhow!("attach-image: {program} could not start: {error}"))?;
    // Dropping the wait (cancelled, timed out) drops the child, which kills it.
    let finished = runtime.block_on(async {
        tokio::select! {
            biased;
            () = signal.cancelled() => None,
            output = tokio::time::timeout(TIMEOUT, child.wait_with_output()) => Some(output),
        }
    });
    let output = match finished {
        None => bail!("attach-image: stopped while rendering {shown}"),
        Some(Err(_)) => bail!(
            "attach-image: {program} took longer than {}s on {shown}; ask for fewer pages",
            TIMEOUT.as_secs()
        ),
        Some(Ok(output)) => {
            output.map_err(|error| anyhow!("attach-image: {program} on {shown}: {error}"))?
        }
    };
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        // poppler prints warnings before the error; the last line says why.
        let reason = stderr
            .lines()
            .rev()
            .find(|line| !line.trim().is_empty())
            .unwrap_or("no reason given");
        bail!("attach-image: {shown} could not be read as a PDF ({program}: {reason})");
    }
    Ok(output.stdout)
}
