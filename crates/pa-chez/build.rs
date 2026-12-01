//! Builds the vendored Chez Scheme (`vendor/chez-scheme`) for the target and links it.
//!
//! The Chez build writes into its source tree, so the vendored tree is copied into `OUT_DIR`
//! first and built there with upstream's own build (`configure` + `make`, or `build.bat` for
//! MSVC). The artifacts pa-chez needs are staged in `OUT_DIR/chez`:
//!
//! - `libkernel.a` (MSVC: `kernel.lib`), the zlib and LZ4 static libraries,
//! - `scheme.h`, which the C shim (`src/shim.c`) compiles against,
//! - `petite.boot` and `scheme.boot`, which `src/boot.rs` embeds with `include_bytes!`,
//! - `link-libs.txt`, the system libraries the kernel needs (from the build's `Mf-config`).
//!
//! `PA_CHEZ_CACHE_DIR` names a cache root shared across builds (CI restores it from a cache
//! keyed by the Chez version and target). It holds one entry per Chez version, target and
//! digest of the vendored tree's manifest and the configure arguments; a present entry is used
//! instead of building, and a missing one is built and stored there (written to a temporary
//! directory and renamed into place, so a concurrent build never sees half an entry).
//!
//! `PA_CHEZ_CHECK_ONLY=1` is for type-check-only lanes on hosts that cannot build Chez for the
//! target (the Windows cross-check on Linux): Chez is not built, the boot files are empty, and
//! the crate links a library that does not exist (`chez_not_built_check_only`), so `cargo
//! check`/`clippy` pass and every link of a binary or test fails. Cargo shares one build-script
//! run between `check` and `build`, so a build script cannot tell them apart; the opt-out is
//! explicit for that reason.

use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The vendored Chez Scheme release; `vendor/chez-scheme/UPSTREAM.md` records its commit.
const CHEZ_VERSION: &str = "10.4.1";

/// The library a check-only build names so that any link fails loudly.
const CHECK_ONLY_LINK_LIB: &str = "chez_not_built_check_only";

/// How the C toolchain for the target drives upstream's build.
enum Toolchain {
    /// `configure` + `make` on a Unix host, natively or as a cross build.
    Unix,
    /// `build.bat` under Visual Studio's tools (`x86_64-pc-windows-msvc` on a Windows host).
    Msvc,
}

/// One build of Chez for one Rust target.
struct Plan {
    /// Chez's machine type, e.g. `ta6le` (threaded, `x86_64`, Linux).
    machine: &'static str,
    toolchain: Toolchain,
    /// `configure` arguments (Unix toolchain only).
    configure_args: Vec<String>,
}

fn main() {
    let manifest_dir = PathBuf::from(env_var("CARGO_MANIFEST_DIR"));
    let vendor = manifest_dir.join("../../vendor/chez-scheme");
    let out_dir = PathBuf::from(env_var("OUT_DIR"));
    let stage = out_dir.join("chez");

    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=src/shim.c");
    println!("cargo:rerun-if-changed={}", vendor.display());
    println!("cargo:rerun-if-env-changed=PA_CHEZ_CACHE_DIR");
    println!("cargo:rerun-if-env-changed=PA_CHEZ_CHECK_ONLY");

    if env::var("PA_CHEZ_CHECK_ONLY").as_deref() == Ok("1") {
        stage_check_only(&stage);
        return;
    }

    let target = env_var("TARGET");
    let host = env_var("HOST");
    let plan = plan_for(&target, &host);
    let key = cache_key(&vendor, &target, &plan);

    if stage.exists() {
        fs::remove_dir_all(&stage).expect("remove the previous staged Chez build");
    }
    // An empty value is unset: a cache root of "" would put the cache in the crate directory.
    if let Some(cache_root) = env::var_os("PA_CHEZ_CACHE_DIR").filter(|root| !root.is_empty()) {
        let entry = PathBuf::from(cache_root).join(&key);
        if !entry.is_dir() {
            let built = build_chez(&vendor, &out_dir, &plan);
            store_in_cache(&built, &entry);
        }
        copy_dir(&entry, &stage).expect("copy the cached Chez build into OUT_DIR");
    } else {
        let built = build_chez(&vendor, &out_dir, &plan);
        fs::rename(&built, &stage).expect("stage the Chez build");
    }

    link(&stage);
    cc::Build::new()
        .file(manifest_dir.join("src/shim.c"))
        .include(&stage)
        .warnings(true)
        .compile("pa_chez_shim");
    println!(
        "cargo:rustc-env=PA_CHEZ_PETITE_BOOT={}",
        stage.join("petite.boot").display()
    );
    println!(
        "cargo:rustc-env=PA_CHEZ_SCHEME_BOOT={}",
        stage.join("scheme.boot").display()
    );
}

fn env_var(name: &str) -> String {
    env::var(name).unwrap_or_else(|_| panic!("cargo sets {name} for build scripts"))
}

/// The Chez machine type and build route for a Rust target. Every route but the native Linux
/// ones is unverified until a CI lane builds it (see the crate README).
fn plan_for(target: &str, host: &str) -> Plan {
    let (machine, toolchain) = match target {
        "x86_64-unknown-linux-gnu" => ("ta6le", Toolchain::Unix),
        "aarch64-unknown-linux-gnu" => ("tarm64le", Toolchain::Unix),
        "x86_64-apple-darwin" => ("ta6osx", Toolchain::Unix),
        "aarch64-apple-darwin" => ("tarm64osx", Toolchain::Unix),
        "x86_64-pc-windows-gnu" => ("ta6nt", Toolchain::Unix),
        "x86_64-pc-windows-msvc" => ("ta6nt", Toolchain::Msvc),
        "aarch64-pc-windows-msvc" => ("tarm64nt", Toolchain::Msvc),
        other => panic!(
            "pa-chez: no Chez Scheme build route for target {other}; add its machine type to \
             build.rs (or set PA_CHEZ_CHECK_ONLY=1 for a type-check-only lane)"
        ),
    };
    let mut configure_args = vec![
        "--threads".to_owned(),
        "--disable-x11".to_owned(),
        "--disable-curses".to_owned(),
        format!("-m={machine}"),
    ];
    if target != host {
        configure_args.push("--cross".to_owned());
        configure_args.push("CC_FOR_BUILD=cc".to_owned());
    }
    match target {
        "x86_64-pc-windows-gnu" => {
            configure_args.push("--toolprefix=x86_64-w64-mingw32-".to_owned());
        }
        "x86_64-apple-darwin" if target != host => {
            configure_args.push("CFLAGS+=-arch x86_64".to_owned());
        }
        "aarch64-apple-darwin" if target != host => {
            configure_args.push("CFLAGS+=-arch arm64".to_owned());
        }
        // Rust links position-independent executables on Linux; the kernel must be PIC
        // whatever the C compiler's default is.
        "x86_64-unknown-linux-gnu" | "aarch64-unknown-linux-gnu" => {
            configure_args.push("CFLAGS+=-fPIC".to_owned());
        }
        _ => {}
    }
    Plan {
        machine,
        toolchain,
        configure_args,
    }
}

/// The cache entry name: version, target, and a digest of the vendored tree's manifest and the
/// configure arguments, so an entry never outlives the sources or flags it was built from.
fn cache_key(vendor: &Path, target: &str, plan: &Plan) -> String {
    let manifest =
        fs::read(vendor.join("MANIFEST.sha256")).expect("read vendor/chez-scheme/MANIFEST.sha256");
    // FNV-1a: a cache key, not an integrity check (the manifest test checks integrity).
    let mut digest: u64 = 0xcbf2_9ce4_8422_2325;
    let flags = plan.configure_args.join(" ");
    for byte in manifest.iter().chain(flags.as_bytes()) {
        digest ^= u64::from(*byte);
        digest = digest.wrapping_mul(0x0100_0000_01b3);
    }
    format!("chez-{CHEZ_VERSION}-{target}-{digest:016x}")
}

/// Copies the vendored tree into `OUT_DIR`, runs upstream's build there, and returns a fresh
/// directory holding the staged artifacts.
fn build_chez(vendor: &Path, out_dir: &Path, plan: &Plan) -> PathBuf {
    let src = out_dir.join("chez-src");
    if src.exists() {
        fs::remove_dir_all(&src).expect("remove the previous Chez build tree");
    }
    copy_dir(vendor, &src).expect("copy vendor/chez-scheme into OUT_DIR");
    let workarea = src.join(plan.machine);
    let (kernel, zlib, lz4) = match plan.toolchain {
        Toolchain::Unix => {
            run(Command::new("sh")
                .arg("./configure")
                .args(&plan.configure_args)
                .current_dir(&src));
            let mut make = Command::new(env::var("MAKE").unwrap_or_else(|_| "make".to_owned()));
            // Share cargo's jobserver with upstream's zuo-driven build.
            if let Ok(flags) = env::var("CARGO_MAKEFLAGS") {
                make.env("MAKEFLAGS", flags);
            }
            run(make.current_dir(&src));
            (
                workarea.join("boot").join(plan.machine).join("libkernel.a"),
                workarea.join("zlib/libz.a"),
                workarea.join("lz4/lib/liblz4.a"),
            )
        }
        Toolchain::Msvc => {
            // `/exe` links the kernel as a static library (`boot/<m>/csv<ver>.lib`), `/MD`
            // matches Rust's dynamic CRT, `/only` builds just that, and `/as-is` skips the
            // submodule update (the vendored tree is not a git checkout).
            run(Command::new("cmd")
                .args([
                    "/C",
                    "build.bat",
                    plan.machine,
                    "/exe",
                    "/MD",
                    "/only",
                    "/as-is",
                ])
                .current_dir(&src));
            let dll_version: String = CHEZ_VERSION.chars().filter(char::is_ascii_digit).collect();
            (
                workarea
                    .join("boot")
                    .join(plan.machine)
                    .join(format!("csv{dll_version}.lib")),
                workarea.join("zlib/zlib.lib"),
                workarea.join("lz4/lib/liblz4.lib"),
            )
        }
    };
    let built = out_dir.join("chez-built");
    if built.exists() {
        fs::remove_dir_all(&built).expect("remove the previous Chez artifacts");
    }
    fs::create_dir_all(&built).expect("create the Chez artifacts directory");
    let boot = workarea.join("boot").join(plan.machine);
    let (kernel_name, zlib_name, lz4_name) = library_file_names(&plan.toolchain);
    for (from, name) in [
        (kernel, kernel_name),
        (zlib, zlib_name),
        (lz4, lz4_name),
        (boot.join("scheme.h"), "scheme.h"),
        (boot.join("petite.boot"), "petite.boot"),
        (boot.join("scheme.boot"), "scheme.boot"),
    ] {
        fs::copy(&from, built.join(name))
            .unwrap_or_else(|e| panic!("copy {} from the Chez build: {e}", from.display()));
    }
    let libs = system_libs(&workarea.join("Mf-config"), &plan.toolchain);
    fs::write(built.join("link-libs.txt"), libs.join("\n")).expect("write link-libs.txt");
    built
}

/// The staged names of the kernel, zlib and LZ4 libraries (`-l` names `kernel`, `z`, `lz4`).
fn library_file_names(toolchain: &Toolchain) -> (&'static str, &'static str, &'static str) {
    match toolchain {
        Toolchain::Unix => ("libkernel.a", "libz.a", "liblz4.a"),
        Toolchain::Msvc => ("kernel.lib", "z.lib", "lz4.lib"),
    }
}

/// The system libraries the kernel links against: the `LIBS` line of the build's `Mf-config`
/// for `configure` builds (`-lm -ldl -lrt -lpthread` on Linux), and the libraries upstream's
/// `c/build.zuo` names for MSVC.
fn system_libs(mf_config: &Path, toolchain: &Toolchain) -> Vec<String> {
    match toolchain {
        Toolchain::Unix => {
            let config = fs::read_to_string(mf_config).expect("read the build's Mf-config");
            let line = config
                .lines()
                .find_map(|line| line.strip_prefix("LIBS="))
                .unwrap_or_default();
            line.split_whitespace()
                .filter_map(|flag| flag.strip_prefix("-l"))
                .map(str::to_owned)
                .collect()
        }
        Toolchain::Msvc => ["rpcrt4", "ole32", "advapi32", "user32"]
            .into_iter()
            .map(str::to_owned)
            .collect(),
    }
}

fn link(stage: &Path) {
    println!("cargo:rustc-link-search=native={}", stage.display());
    for lib in ["kernel", "z", "lz4"] {
        println!("cargo:rustc-link-lib=static={lib}");
    }
    let libs = fs::read_to_string(stage.join("link-libs.txt")).expect("read link-libs.txt");
    for lib in libs.lines().filter(|line| !line.is_empty()) {
        println!("cargo:rustc-link-lib={lib}");
    }
}

/// Stores a fresh build under its cache key, atomically: a concurrent build that finds the
/// entry finds all of it.
fn store_in_cache(built: &Path, entry: &Path) {
    let parent = entry.parent().expect("a cache entry has a parent");
    fs::create_dir_all(parent).expect("create PA_CHEZ_CACHE_DIR");
    let mut name = entry
        .file_name()
        .expect("a cache entry has a name")
        .to_owned();
    name.push(format!(".tmp-{}", std::process::id()));
    let temp = parent.join(name);
    if temp.exists() {
        fs::remove_dir_all(&temp).expect("remove a stale temporary cache entry");
    }
    copy_dir(built, &temp).expect("write the Chez build into PA_CHEZ_CACHE_DIR");
    if fs::rename(&temp, entry).is_err() {
        // Another build stored the same entry first; theirs is equivalent.
        fs::remove_dir_all(&temp).expect("remove the redundant temporary cache entry");
    }
}

/// A check-only stage: empty boot files for `include_bytes!` and a link that cannot succeed.
fn stage_check_only(stage: &Path) {
    fs::create_dir_all(stage).expect("create the check-only stage");
    for name in ["petite.boot", "scheme.boot"] {
        fs::write(stage.join(name), b"").expect("write an empty boot file");
    }
    println!("cargo:rustc-link-lib=dylib={CHECK_ONLY_LINK_LIB}");
    println!(
        "cargo:rustc-env=PA_CHEZ_PETITE_BOOT={}",
        stage.join("petite.boot").display()
    );
    println!(
        "cargo:rustc-env=PA_CHEZ_SCHEME_BOOT={}",
        stage.join("scheme.boot").display()
    );
    println!("cargo:warning=pa-chez: PA_CHEZ_CHECK_ONLY=1, Chez is not built and nothing links");
}

fn run(command: &mut Command) {
    let description = format!("{command:?}");
    let status = command
        .status()
        .unwrap_or_else(|e| panic!("pa-chez: could not start {description}: {e}"));
    assert!(status.success(), "pa-chez: {description} failed: {status}");
}

/// Copies a directory tree, keeping file permissions (`configure` and its helpers must stay
/// executable).
fn copy_dir(from: &Path, to: &Path) -> io::Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let target = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir(&entry.path(), &target)?;
        } else {
            fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}
