//! `vendor/chez-scheme` is upstream Chez Scheme, unmodified: every file matches its
//! `MANIFEST.sha256` entry (the upstream file's SHA-256), and no file is missing or unlisted.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

/// Files of the vendored directory that are this repository's, not upstream's.
const OWN_FILES: &[&str] = &[".gitattributes", "MANIFEST.sha256", "UPSTREAM.md"];

fn vendor_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../vendor/chez-scheme")
}

fn files_under(root: &Path, dir: &Path, out: &mut Vec<String>) {
    for entry in fs::read_dir(dir).expect("read a vendored directory") {
        let path = entry.expect("read a directory entry").path();
        if path.is_dir() {
            files_under(root, &path, out);
        } else {
            let relative = path.strip_prefix(root).expect("a path under the root");
            let parts: Vec<_> = relative
                .components()
                .map(|c| c.as_os_str().to_str().expect("UTF-8 vendored path"))
                .collect();
            out.push(parts.join("/"));
        }
    }
}

#[test]
fn every_vendored_file_matches_its_upstream_hash() {
    let root = vendor_dir();
    let manifest = fs::read_to_string(root.join("MANIFEST.sha256")).expect("read the manifest");
    let expected: BTreeMap<String, String> = manifest
        .lines()
        .map(|line| {
            let (hash, path) = line.split_once("  ").expect("`<sha256>  <path>` lines");
            (path.to_owned(), hash.to_owned())
        })
        .collect();

    let mut present = Vec::new();
    files_under(&root, &root, &mut present);
    let actual: BTreeMap<String, String> = present
        .into_iter()
        .filter(|path| !OWN_FILES.contains(&path.as_str()))
        .map(|path| {
            let bytes = fs::read(root.join(&path)).expect("read a vendored file");
            let mut hex = String::new();
            for byte in Sha256::digest(&bytes) {
                write!(hex, "{byte:02x}").expect("write to a String");
            }
            (path, hex)
        })
        .collect();

    assert_eq!(actual, expected);
}
