//! `install`: the release binaries a site runs, each checked against the
//! SHA-256 the site file pins, under `<root>/<name>/<version>/<name>`.
//!
//! The download is checked against the pinned digest, not one fetched beside
//! it. A program taken from an archive has a digest of its own, checked after
//! it is read out. The new file is written beside the old one, asked for its
//! version, and renamed over it, so a reader sees the old program or the new
//! one and never a part of either. One install runs at a time under
//! `<root>/.install.lock`.
//!
//! Everything runs in this process: HTTPS through rustls with the Mozilla
//! root certificates built in (no certificate store of the host is read),
//! xz and tar through their Rust decoders. No other program runs, apart from
//! the new program itself, asked for its version. A proxy is used only when
//! the site file names one; no environment variable chooses one.

use crate::schema::{Install, InstallTool};
use crate::util;
use sha2::{Digest, Sha256};
use std::fs::{File, OpenOptions};
use std::io::{BufReader, Read, Seek, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;

/// Where a tool is installed.
pub fn dest(inst: &Install, t: &InstallTool) -> PathBuf {
    Path::new(&inst.root)
        .join(&t.name)
        .join(&t.version)
        .join(&t.name)
}

/// The digest the installed program must have.
pub fn program_digest(t: &InstallTool) -> &str {
    t.program_sha256.as_deref().unwrap_or(&t.sha256)
}

/// The file name of an asset: the last part of its URL's path.
pub fn asset_name(t: &InstallTool) -> &str {
    let path = t.url.split(['?', '#']).next().unwrap_or(&t.url);
    path.rsplit('/').next().unwrap_or(path)
}

/// SHA-256 of a regular file, as lowercase hex. A symbolic link, a directory
/// or a special file is an error.
pub fn sha256_file(path: &Path) -> Result<String, String> {
    let meta = std::fs::symlink_metadata(path).map_err(|e| format!("{}: {e}", path.display()))?;
    if !meta.file_type().is_file() {
        return Err(format!("{}: not a regular file", path.display()));
    }
    let mut file = util::open_regular_file(path).map_err(|e| format!("{}: {e}", path.display()))?;
    sha256_reader(&mut file).map_err(|e| format!("{}: {e}", path.display()))
}

fn sha256_reader(r: &mut dyn Read) -> std::io::Result<String> {
    let mut hash = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = r.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hash.update(&buf[..n]);
    }
    Ok(util::hex_lower(&hash.finalize()))
}

/// The tools named, or every tool when `only` is empty. A name the table
/// does not have is an error.
pub fn selected<'a>(inst: &'a Install, only: &[String]) -> Result<Vec<&'a InstallTool>, String> {
    for name in only {
        if !inst.tools.iter().any(|t| &t.name == name) {
            return Err(format!("--tool {name}: [[install.tools]] has no such name"));
        }
    }
    Ok(inst
        .tools
        .iter()
        .filter(|t| only.is_empty() || only.contains(&t.name))
        .collect())
}

/// Every problem of the installed programs: one that is missing, not a
/// regular file, or without its pinned digest. Nothing is written.
pub fn verify(inst: &Install, tools: &[&InstallTool]) -> Vec<String> {
    let mut bad = Vec::new();
    for t in tools {
        let path = dest(inst, t);
        let want = program_digest(t);
        match sha256_file(&path) {
            Err(e) => bad.push(format!("{} {}: {e}", t.name, t.version)),
            Ok(got) if got != want => bad.push(format!(
                "{} {}: {} has sha256 {got}, not the pinned {want}",
                t.name,
                t.version,
                path.display()
            )),
            Ok(_) => {}
        }
    }
    bad
}

/// The lock every install takes, held until the value is dropped.
struct Lock(#[allow(dead_code)] File);

fn lock(root: &Path) -> Result<Lock, String> {
    let path = root.join(".install.lock");
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(&path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    loop {
        // SAFETY: the descriptor belongs to `file`, which outlives the call.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } == 0 {
            return Ok(Lock(file));
        }
        let e = std::io::Error::last_os_error();
        if e.kind() != std::io::ErrorKind::Interrupted {
            return Err(format!("lock {}: {e}", path.display()));
        }
    }
}

/// A new file of `mode` that must not exist yet.
fn create_new(path: &Path, mode: u32) -> Result<File, String> {
    OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(mode)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// rustls with *ring*. rustls deprecates it for lacking post-quantum key
/// exchange, which protects the secrecy of a session. These downloads are
/// public release assets, each checked against a SHA-256 the site file pins,
/// so the session's secrecy protects nothing here, and *ring* keeps the build
/// free of the C toolchain aws-lc needs.
#[allow(deprecated)]
fn ring_provider() -> rustls::crypto::CryptoProvider {
    rustls::crypto::ring::default_provider()
}

/// The HTTPS agent: HTTPS only, Mozilla roots, the site's proxy or none.
fn agent(inst: &Install) -> Result<ureq::Agent, String> {
    let tls = ureq::tls::TlsConfig::builder()
        .provider(ureq::tls::TlsProvider::Rustls)
        .root_certs(ureq::tls::RootCerts::WebPki)
        .unversioned_rustls_crypto_provider(Arc::new(ring_provider()))
        .build();
    let proxy = match &inst.proxy {
        Some(p) => Some(ureq::Proxy::new(p).map_err(|e| format!("install.proxy: {e}"))?),
        None => None,
    };
    let config = ureq::Agent::config_builder()
        .https_only(true)
        .tls_config(tls)
        .proxy(proxy)
        .timeout_global(Some(std::time::Duration::from_secs(inst.timeout_seconds)))
        .build();
    Ok(ureq::Agent::new_with_config(config))
}

/// Write the asset of `t` to `to`: read from `asset_dir` when the site file
/// names one, else downloaded.
fn fetch(inst: &Install, t: &InstallTool, to: &Path) -> Result<(), String> {
    let mut out = create_new(to, 0o600)?;
    match &inst.asset_dir {
        Some(dir) => {
            let from = Path::new(dir).join(asset_name(t));
            let mut file =
                util::open_regular_file(&from).map_err(|e| format!("{}: {e}", from.display()))?;
            std::io::copy(&mut file, &mut out).map_err(|e| format!("{}: {e}", from.display()))?;
        }
        None => {
            let mut res = agent(inst)?
                .get(&t.url)
                .call()
                .map_err(|e| format!("{}: {e}", t.url))?;
            std::io::copy(&mut res.body_mut().as_reader(), &mut out)
                .map_err(|e| format!("{}: {e}", t.url))?;
        }
    }
    out.sync_all().map_err(|e| format!("{}: {e}", to.display()))
}

/// Copy `member` of the `.tar.xz` file `asset` to `to`, a new file. Only that
/// member is read, and it must be a regular file; nothing else is written.
fn take_member(asset: &Path, member: &str, work: &Path, to: &Path) -> Result<(), String> {
    let tar_path = work.join("asset.tar");
    let mut tar = create_new(&tar_path, 0o600)?;
    let mut input =
        BufReader::new(File::open(asset).map_err(|e| format!("{}: {e}", asset.display()))?);
    lzma_rs::xz_decompress(&mut input, &mut tar)
        .map_err(|e| format!("{}: not xz: {e}", asset.display()))?;
    tar.rewind()
        .map_err(|e| format!("{}: {e}", tar_path.display()))?;
    let mut archive = tar::Archive::new(tar);
    let entries = archive
        .entries()
        .map_err(|e| format!("{}: not a tar archive: {e}", asset.display()))?;
    for entry in entries {
        let mut entry = entry.map_err(|e| format!("{}: {e}", asset.display()))?;
        let path = entry
            .path()
            .map_err(|e| format!("{}: {e}", asset.display()))?;
        if path != Path::new(member) {
            continue;
        }
        if !entry.header().entry_type().is_file() {
            return Err(format!(
                "{}: {member} is not a regular file",
                asset.display()
            ));
        }
        let mut out = create_new(to, 0o600)?;
        std::io::copy(&mut entry, &mut out).map_err(|e| format!("{}: {e}", to.display()))?;
        return out.sync_all().map_err(|e| format!("{}: {e}", to.display()));
    }
    Err(format!("{}: has no {member}", asset.display()))
}

/// Install one tool through `work`, a private directory of the caller's.
fn install_one(
    inst: &Install,
    t: &InstallTool,
    work: &Path,
    log: &dyn Fn(&str),
) -> Result<(), String> {
    let path = dest(inst, t);
    let want = program_digest(t);
    match sha256_file(&path) {
        Ok(got) if got == want => {
            log(&format!(
                "{} {}: already at {}",
                t.name,
                t.version,
                path.display()
            ));
            return Ok(());
        }
        Ok(_) => log(&format!(
            "{} {}: {} does not have the pinned sha256; installing it again",
            t.name,
            t.version,
            path.display()
        )),
        Err(_) => {}
    }
    let tool_work = work.join(&t.name);
    std::fs::DirBuilder::new()
        .mode(0o700)
        .create(&tool_work)
        .map_err(|e| format!("{}: {e}", tool_work.display()))?;
    let asset = tool_work.join("asset");
    fetch(inst, t, &asset)?;
    let got = sha256_file(&asset)?;
    if got != t.sha256 {
        return Err(format!(
            "{}: the asset has sha256 {got}, not the pinned {}",
            t.url, t.sha256
        ));
    }
    let program = match &t.member {
        Some(member) => {
            let program = tool_work.join("program");
            take_member(&asset, member, &tool_work, &program)?;
            program
        }
        None => asset,
    };
    let got = sha256_file(&program)?;
    if got != want {
        return Err(format!(
            "{} {}: the program has sha256 {got}, not the pinned {want}",
            t.name, t.version
        ));
    }
    let parent = path.parent().expect("dest has a parent");
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o755)
        .create(parent)
        .map_err(|e| format!("{}: {e}", parent.display()))?;
    let new = parent.join(format!(".{}.new", t.name));
    match std::fs::remove_file(&new) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("{}: {e}", new.display())),
    }
    {
        let mut from =
            util::open_regular_file(&program).map_err(|e| format!("{}: {e}", program.display()))?;
        let mut to = create_new(&new, 0o755)?;
        std::io::copy(&mut from, &mut to)
            .and_then(|_| to.flush())
            .and_then(|()| to.sync_all())
            .map_err(|e| format!("{}: {e}", new.display()))?;
    }
    let reported = Command::new(&new)
        .arg("--version")
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run {} --version: {e}", new.display()))
        .and_then(|o| {
            let out = String::from_utf8_lossy(&o.stdout).into_owned();
            if o.status.success() && out.contains(&t.version) {
                Ok(())
            } else {
                Err(format!(
                    "{} --version exited {} and printed `{}`, not version {}",
                    new.display(),
                    o.status,
                    out.trim(),
                    t.version
                ))
            }
        });
    if let Err(e) = reported {
        let _ = std::fs::remove_file(&new);
        return Err(e);
    }
    std::fs::rename(&new, &path).map_err(|e| format!("{}: {e}", path.display()))?;
    log(&format!(
        "{} {}: installed at {}",
        t.name,
        t.version,
        path.display()
    ));
    Ok(())
}

/// Install each tool that does not have its pinned digest, under the lock.
/// The first failure stops the install; a tool installed before it stays.
pub fn install(inst: &Install, tools: &[&InstallTool], log: &dyn Fn(&str)) -> Result<(), String> {
    let root = Path::new(&inst.root);
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o755)
        .create(root)
        .map_err(|e| format!("{}: {e}", root.display()))?;
    let _lock = lock(root)?;
    let work = util::private_dir_in(root, ".install-work")
        .map_err(|e| format!("cannot make a work directory: {e}"))?;
    let result = tools
        .iter()
        .try_for_each(|t| install_one(inst, t, &work, log));
    let _ = std::fs::remove_dir_all(&work);
    result
}
