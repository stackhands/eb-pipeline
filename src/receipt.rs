//! The admission receipt of a guest phase: the host seals the context of an
//! admitted phase (its argv, job, inode counts and the hashes of its inputs)
//! in a mode-0600 receipt, and the guest checks that receipt against the
//! digest on its kernel command line and the phase it is about to run.
//!
//! The receipt is canonical JSON: sorted keys, no whitespace, non-ASCII
//! escaped as `\uXXXX`, one trailing newline. Every path is opened component
//! by component without following a symbolic link.
//!
//! Each refusal is a short code (`receipt: CODE`, status 2).

use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::ffi::CString;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;

const MAX_JSON: u64 = 4 * 1024 * 1024;
const MAX_FILE: u64 = 128 * 1024 * 1024;
const MAX_SOURCES: usize = 4096;
const MAX_ARGV: usize = 128;
const MAX_PATH: usize = 4096;
const MAX_TEXT: usize = 256;
const MAX_JOBID: usize = 20;
const MAX_ARG: usize = 4096;
const MAX_INODES: u64 = 1 << 40;
const MAX_START: u64 = 4_000_000_000_000;
const READ_CHUNK: usize = 64 * 1024;

const CONTEXT_KEYS: &[&str] = &[
    "argv",
    "cluster",
    "cpu_target",
    "footprint_inodes",
    "job_id",
    "job_start",
    "list_path",
    "margin_inodes",
    "prefix",
    "source_paths",
];
const RECEIPT_KEYS: &[&str] = &[
    "argv",
    "cluster",
    "cpu_target",
    "footprint_inodes",
    "job_id",
    "job_start",
    "list_sha256",
    "margin_inodes",
    "nonce",
    "prefix",
    "schema",
    "sources",
];
const SELECTION_KEYS: &[&str] = &["optional_source_paths", "source_bindings"];

/// A refusal: the code `receipt:` prints.
#[derive(Debug, PartialEq)]
pub struct Bad(pub String);

type R<T> = Result<T, Bad>;

fn bad<T>(code: &str) -> R<T> {
    Err(Bad(code.to_string()))
}

fn keys_with(base: &[&str], extra: bool) -> Vec<String> {
    let mut v: Vec<String> = base.iter().map(|s| s.to_string()).collect();
    if extra {
        v.extend(SELECTION_KEYS.iter().map(|s| s.to_string()));
    }
    v.sort();
    v
}

fn sorted_keys(o: &Map<String, Value>) -> Vec<String> {
    let mut v: Vec<String> = o.keys().cloned().collect();
    v.sort();
    v
}

// ---------------------------------------------------------------- values

fn int(v: &Value, limit: u64) -> R<u64> {
    match v.as_u64() {
        Some(n) if v.is_u64() && n <= limit => Ok(n),
        _ => bad("int"),
    }
}

fn text(v: &Value, limit: usize) -> R<&str> {
    match v.as_str() {
        Some(s) if !s.is_empty() && s.chars().count() <= limit && !s.contains('\0') => Ok(s),
        _ => bad("text"),
    }
}

fn hex64(v: &Value) -> R<&str> {
    match v.as_str() {
        Some(s) if is_hex(s, 64) => Ok(s),
        _ => bad("hash"),
    }
}

fn is_hex(s: &str, n: usize) -> bool {
    s.len() == n
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn job_id(v: &Value) -> R<()> {
    let s = text(v, MAX_JOBID)?;
    if !s.bytes().all(|b| b.is_ascii_digit()) || s.starts_with('0') {
        return bad("jobid");
    }
    Ok(())
}

fn job_start(v: &Value) -> R<()> {
    if !(v.is_u64() || v.is_i64()) {
        return bad("int");
    }
    match v.as_u64() {
        Some(n) if (1..=MAX_START).contains(&n) => Ok(()),
        _ => bad("start"),
    }
}

/// An absolute path that `os.path.normpath` leaves as it is.
pub fn normal_absolute(s: &str) -> bool {
    if s == "/" || s == "//" {
        return true;
    }
    let rest = if let Some(r) = s.strip_prefix("//").filter(|r| !r.starts_with('/')) {
        r
    } else if let Some(r) = s.strip_prefix('/') {
        r
    } else {
        return false;
    };
    rest.split('/')
        .all(|c| !c.is_empty() && c != "." && c != "..")
}

fn abs_path(v: &Value) -> R<&str> {
    let s = text(v, MAX_PATH)?;
    if !normal_absolute(s) {
        return bad("path");
    }
    Ok(s)
}

fn check_argv(v: &Value) -> R<Vec<String>> {
    let Some(a) = v.as_array() else {
        return bad("argv");
    };
    if a.is_empty() || a.len() > MAX_ARGV {
        return bad("argv");
    }
    let mut out = Vec::new();
    for x in a {
        out.push(text(x, MAX_ARG)?.to_string());
    }
    if !out[0].starts_with('/') {
        return bad("argv");
    }
    Ok(out)
}

fn str_list(v: &Value) -> Option<Vec<String>> {
    v.as_array()?
        .iter()
        .map(|x| x.as_str().map(String::from))
        .collect()
}

fn check_selection(o: &Map<String, Value>, source_paths: &[String]) -> R<()> {
    let Some(optional) = str_list(&o["optional_source_paths"]) else {
        return bad("optional-sources");
    };
    let mut uniq = optional.clone();
    uniq.sort();
    uniq.dedup();
    if uniq.len() != optional.len() || !optional.iter().all(|p| source_paths.contains(p)) {
        return bad("optional-sources");
    }
    for p in &optional {
        abs_path(&Value::String(p.clone()))?;
    }
    let Some(rows) = o["source_bindings"].as_array() else {
        return bad("bindings");
    };
    if rows.len() > MAX_SOURCES {
        return bad("bindings");
    }
    let mut seen = std::collections::HashSet::new();
    for row in rows {
        let Some(r) = row.as_object() else {
            return bad("bindings");
        };
        if sorted_keys(r) != ["logical", "physical"] {
            return bad("bindings");
        }
        for v in r.values() {
            abs_path(v)?;
        }
        if !seen.insert(r["logical"].as_str().unwrap_or_default().to_string()) {
            return bad("bindings");
        }
    }
    Ok(())
}

/// Check a context and return its source paths.
fn check_context(c: &Value) -> R<Vec<String>> {
    let Some(o) = c.as_object() else {
        return bad("context");
    };
    let keys = sorted_keys(o);
    let v2 = keys == keys_with(CONTEXT_KEYS, true);
    if !v2 && keys != keys_with(CONTEXT_KEYS, false) {
        return bad("context");
    }
    let Some(sources) = str_list(&o["source_paths"]) else {
        return bad("sources");
    };
    let mut uniq = sources.clone();
    uniq.sort();
    uniq.dedup();
    if sources.is_empty() || sources.len() > MAX_SOURCES || uniq.len() != sources.len() {
        return bad("sources");
    }
    text(&o["cluster"], MAX_TEXT)?;
    job_id(&o["job_id"])?;
    text(&o["cpu_target"], MAX_TEXT)?;
    job_start(&o["job_start"])?;
    int(&o["footprint_inodes"], MAX_INODES)?;
    int(&o["margin_inodes"], MAX_INODES)?;
    abs_path(&o["prefix"])?;
    abs_path(&o["list_path"])?;
    check_argv(&o["argv"])?;
    for s in &sources {
        abs_path(&Value::String(s.clone()))?;
    }
    if v2 {
        check_selection(o, &sources)?;
    }
    Ok(sources)
}

// ---------------------------------------------------------------- JSON

/// Python's `json.dumps(obj, sort_keys=True, separators=(",", ":"))` plus a
/// newline: the receipt's canonical bytes.
pub fn canonical(v: &Value) -> R<Vec<u8>> {
    fn put(v: &Value, out: &mut String) -> R<()> {
        match v {
            Value::Null => out.push_str("null"),
            Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Value::Number(n) if n.is_u64() || n.is_i64() => out.push_str(&n.to_string()),
            Value::Number(_) => return bad("float"),
            Value::String(s) => quote(s, out),
            Value::Array(a) => {
                out.push('[');
                for (i, x) in a.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    put(x, out)?;
                }
                out.push(']');
            }
            Value::Object(o) => {
                out.push('{');
                for (i, k) in sorted_keys(o).iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    quote(k, out);
                    out.push(':');
                    put(&o[k], out)?;
                }
                out.push('}');
            }
        }
        Ok(())
    }
    let mut s = String::new();
    put(v, &mut s)?;
    s.push('\n');
    if s.len() as u64 > MAX_JSON {
        return bad("size");
    }
    Ok(s.into_bytes())
}

fn quote(s: &str, out: &mut String) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 || (c as u32) > 0x7e => {
                let mut buf = [0u16; 2];
                for u in c.encode_utf16(&mut buf) {
                    out.push_str(&format!("\\u{u:04x}"));
                }
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Parse JSON, refusing a key that appears twice in one object.
fn loads(data: &[u8], code: &str) -> R<Value> {
    struct Strict(Value);
    impl<'de> serde::Deserialize<'de> for Strict {
        fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct V;
            impl<'de> serde::de::Visitor<'de> for V {
                type Value = Strict;
                fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    f.write_str("JSON")
                }
                fn visit_bool<E>(self, b: bool) -> Result<Strict, E> {
                    Ok(Strict(Value::Bool(b)))
                }
                fn visit_i64<E>(self, n: i64) -> Result<Strict, E> {
                    Ok(Strict(Value::from(n)))
                }
                fn visit_u64<E>(self, n: u64) -> Result<Strict, E> {
                    Ok(Strict(Value::from(n)))
                }
                fn visit_f64<E>(self, n: f64) -> Result<Strict, E> {
                    Ok(Strict(
                        serde_json::Number::from_f64(n).map_or(Value::Null, Value::Number),
                    ))
                }
                fn visit_str<E>(self, s: &str) -> Result<Strict, E> {
                    Ok(Strict(Value::String(s.to_string())))
                }
                fn visit_string<E>(self, s: String) -> Result<Strict, E> {
                    Ok(Strict(Value::String(s)))
                }
                fn visit_unit<E>(self) -> Result<Strict, E> {
                    Ok(Strict(Value::Null))
                }
                fn visit_seq<A: serde::de::SeqAccess<'de>>(
                    self,
                    mut a: A,
                ) -> Result<Strict, A::Error> {
                    let mut v = Vec::new();
                    while let Some(Strict(x)) = a.next_element()? {
                        v.push(x);
                    }
                    Ok(Strict(Value::Array(v)))
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut a: A,
                ) -> Result<Strict, A::Error> {
                    let mut m = Map::new();
                    while let Some((k, Strict(x))) = a.next_entry::<String, Strict>()? {
                        if m.insert(k, x).is_some() {
                            return Err(serde::de::Error::custom("duplicate"));
                        }
                    }
                    Ok(Strict(Value::Object(m)))
                }
            }
            d.deserialize_any(V)
        }
    }
    let text = std::str::from_utf8(data).map_err(|_| Bad(code.into()))?;
    match serde_json::from_str::<Strict>(text) {
        Ok(Strict(v)) => Ok(v),
        Err(e) if e.to_string().starts_with("duplicate") => bad("duplicate"),
        Err(_) => bad(code),
    }
}

// ---------------------------------------------------------------- files

fn cstr(s: &str) -> R<CString> {
    CString::new(s).or_else(|_| bad("path"))
}

fn open_at(
    dir: libc::c_int,
    name: &str,
    flags: libc::c_int,
    mode: libc::mode_t,
) -> std::io::Result<OwnedFd> {
    let c = CString::new(name).map_err(|_| std::io::Error::from_raw_os_error(libc::EINVAL))?;
    // SAFETY: a valid directory descriptor and NUL-terminated name.
    let fd = unsafe {
        libc::openat(
            dir,
            c.as_ptr(),
            flags | libc::O_CLOEXEC,
            mode as libc::c_uint,
        )
    };
    if fd < 0 {
        Err(std::io::Error::last_os_error())
    } else {
        // SAFETY: a descriptor this call just opened.
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }
}

fn fstat(fd: &OwnedFd) -> R<libc::stat> {
    // SAFETY: an open descriptor and a zeroed stat buffer.
    unsafe {
        let mut st: libc::stat = std::mem::zeroed();
        if libc::fstat(fd.as_raw_fd(), &mut st) != 0 {
            return bad("open");
        }
        Ok(st)
    }
}

fn is_reg(st: &libc::stat) -> bool {
    st.st_mode & libc::S_IFMT == libc::S_IFREG
}

fn is_dir(st: &libc::stat) -> bool {
    st.st_mode & libc::S_IFMT == libc::S_IFDIR
}

type Ident = (u64, u64, i64, i64, i64);

fn ident(st: &libc::stat) -> Ident {
    (
        st.st_dev,
        st.st_ino,
        st.st_size,
        st.st_mtime,
        st.st_mtime_nsec,
    )
}

fn open_code(e: &std::io::Error) -> Bad {
    Bad(if e.raw_os_error() == Some(libc::ELOOP) {
        "symlink"
    } else {
        "open"
    }
    .into())
}

/// The parent directory of PATH, opened without following a link, and the
/// leaf name.
fn walk_parent(path: &str) -> R<(OwnedFd, String)> {
    abs_path(&Value::String(path.to_string()))?;
    let parts: Vec<&str> = path.split('/').skip(1).collect();
    if parts.is_empty() || parts.iter().any(|p| p.is_empty()) {
        return bad("path");
    }
    let mut cur = open_at(libc::AT_FDCWD, "/", libc::O_RDONLY | libc::O_DIRECTORY, 0)
        .map_err(|e| open_code(&e))?;
    for part in &parts[..parts.len() - 1] {
        let next = open_at(
            cur.as_raw_fd(),
            part,
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
            0,
        )
        .map_err(|e| open_code(&e))?;
        if !is_dir(&fstat(&next)?) {
            return bad("path");
        }
        cur = next;
    }
    Ok((cur, parts[parts.len() - 1].to_string()))
}

fn open_leaf(path: &str) -> R<OwnedFd> {
    let (dir, leaf) = walk_parent(path)?;
    open_at(
        dir.as_raw_fd(),
        &leaf,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
        0,
    )
    .map_err(|e| open_code(&e))
}

fn read_some(fd: &OwnedFd, buf: &mut [u8]) -> R<usize> {
    loop {
        // SAFETY: a valid buffer of the given length.
        let n = unsafe { libc::read(fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
        if n >= 0 {
            return Ok(n as usize);
        }
        if std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return bad("read");
        }
    }
}

fn read_regular(path: &str, max: u64, receipt_mode: bool) -> R<Vec<u8>> {
    let fd = open_leaf(path)?;
    let st = fstat(&fd)?;
    if !is_reg(&st) {
        return bad("type");
    }
    if receipt_mode && st.st_mode & 0o7777 != 0o600 {
        return bad("mode");
    }
    if st.st_size as u64 > max {
        return bad("size");
    }
    let size = st.st_size as usize;
    let mut data = vec![0u8; size];
    let mut got = 0;
    while got < size {
        let end = (got + READ_CHUNK).min(size);
        let n = read_some(&fd, &mut data[got..end])?;
        if n == 0 {
            return bad("truncated");
        }
        got += n;
    }
    if ident(&fstat(&fd)?) != ident(&st) {
        return bad("mutated");
    }
    Ok(data)
}

fn hash_file(path: &str) -> R<String> {
    let fd = open_leaf(path)?;
    let st = fstat(&fd)?;
    if !is_reg(&st) {
        return bad("type");
    }
    if st.st_size as u64 > MAX_FILE {
        return bad("size");
    }
    let id = ident(&st);
    let mut h = Sha256::new();
    let mut remaining = st.st_size as usize;
    let mut buf = vec![0u8; READ_CHUNK];
    while remaining > 0 {
        let want = remaining.min(READ_CHUNK);
        let n = read_some(&fd, &mut buf[..want])?;
        if n == 0 {
            return bad("truncated");
        }
        h.update(&buf[..n]);
        remaining -= n;
        if ident(&fstat(&fd)?) != id {
            return bad("mutated");
        }
    }
    if ident(&fstat(&fd)?) != id {
        return bad("mutated");
    }
    Ok(hex(&h.finalize()))
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// True when only a missing component makes PATH absent; a link, a
/// non-directory parent or a leaf that is not a regular file refuses.
fn optional_missing(path: &str) -> R<bool> {
    abs_path(&Value::String(path.to_string()))?;
    let parts: Vec<&str> = path.split('/').skip(1).collect();
    let mut cur = open_at(libc::AT_FDCWD, "/", libc::O_RDONLY | libc::O_DIRECTORY, 0)
        .map_err(|e| open_code(&e))?;
    for (i, part) in parts.iter().enumerate() {
        let c = cstr(part)?;
        // SAFETY: a valid directory descriptor, name and zeroed buffer.
        let st = unsafe {
            let mut st: libc::stat = std::mem::zeroed();
            if libc::fstatat(
                cur.as_raw_fd(),
                c.as_ptr(),
                &mut st,
                libc::AT_SYMLINK_NOFOLLOW,
            ) != 0
            {
                if std::io::Error::last_os_error().raw_os_error() == Some(libc::ENOENT) {
                    return Ok(true);
                }
                return bad("open");
            }
            st
        };
        if st.st_mode & libc::S_IFMT == libc::S_IFLNK {
            return bad("symlink");
        }
        if i == parts.len() - 1 {
            if !is_reg(&st) {
                return bad("type");
            }
            return Ok(false);
        }
        if !is_dir(&st) {
            return bad("path");
        }
        cur = open_at(
            cur.as_raw_fd(),
            part,
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW,
            0,
        )
        .map_err(|e| open_code(&e))?;
    }
    bad("path")
}

fn source_hash(path: &str, optional: bool) -> R<Value> {
    if optional && optional_missing(path)? {
        return Ok(Value::Null);
    }
    Ok(Value::String(hash_file(path)?))
}

fn write_all(fd: &OwnedFd, mut data: &[u8]) -> R<()> {
    while !data.is_empty() {
        // SAFETY: a valid buffer.
        let n = unsafe { libc::write(fd.as_raw_fd(), data.as_ptr().cast(), data.len()) };
        if n < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        if n <= 0 {
            return bad("write");
        }
        data = &data[n as usize..];
    }
    Ok(())
}

fn random_hex(n: usize) -> R<String> {
    let mut buf = vec![0u8; n];
    let mut got = 0;
    while got < n {
        // SAFETY: a valid buffer of the remaining length.
        let r = unsafe { libc::getrandom(buf[got..].as_mut_ptr().cast(), n - got, 0) };
        if r < 0 {
            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return bad("random");
        }
        got += r as usize;
    }
    Ok(hex(&buf))
}

/// Write PAYLOAD to PATH as mode 0600 through a temporary name in the same
/// directory, then rename it into place.
fn publish(path: &str, payload: &[u8]) -> R<()> {
    let (dir, leaf) = walk_parent(path)?;
    let tmp = format!(".receipt-{}-{}.tmp", std::process::id(), random_hex(4)?);
    let unlink = |name: &str| {
        if let Ok(c) = CString::new(name) {
            // SAFETY: a valid directory descriptor and name.
            unsafe { libc::unlinkat(dir.as_raw_fd(), c.as_ptr(), 0) };
        }
    };
    let result = (|| -> R<()> {
        let fd = open_at(
            dir.as_raw_fd(),
            &tmp,
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW,
            0o600,
        )
        .map_err(|e| open_code(&e))?;
        // SAFETY: an open descriptor.
        if unsafe { libc::fchmod(fd.as_raw_fd(), 0o600) } != 0 {
            return bad("open");
        }
        write_all(&fd, payload)?;
        // SAFETY: an open descriptor.
        if unsafe { libc::fsync(fd.as_raw_fd()) } != 0 {
            return bad("write");
        }
        drop(fd);
        let (a, b) = (cstr(&tmp)?, cstr(&leaf)?);
        // SAFETY: valid descriptors and names.
        if unsafe { libc::renameat(dir.as_raw_fd(), a.as_ptr(), dir.as_raw_fd(), b.as_ptr()) } != 0
        {
            let e = std::io::Error::last_os_error();
            return Err(open_code(&e));
        }
        // SAFETY: an open descriptor.
        unsafe { libc::fsync(dir.as_raw_fd()) };
        Ok(())
    })();
    if result.is_err() {
        unlink(&tmp);
    }
    result
}

// ---------------------------------------------------------------- receipt

/// Seal CONTEXT in a receipt at PATH; return the receipt's SHA-256.
pub fn freeze(path: &str, context: &Value) -> R<String> {
    let sources = check_context(context)?;
    let c = context.as_object().expect("checked");
    let v2 = c.contains_key("optional_source_paths");
    let optional = c
        .get("optional_source_paths")
        .and_then(str_list)
        .unwrap_or_default();
    let mut rows = Vec::new();
    for s in &sources {
        let mut row = Map::new();
        row.insert("path".into(), Value::String(s.clone()));
        row.insert("sha256".into(), source_hash(s, optional.contains(s))?);
        rows.push(Value::Object(row));
    }
    let mut body = Map::new();
    for k in [
        "argv",
        "cluster",
        "cpu_target",
        "footprint_inodes",
        "job_id",
        "job_start",
        "margin_inodes",
        "prefix",
    ] {
        body.insert(k.into(), c[k].clone());
    }
    body.insert(
        "list_sha256".into(),
        Value::String(hash_file(c["list_path"].as_str().unwrap_or_default())?),
    );
    body.insert("nonce".into(), Value::String(random_hex(16)?));
    body.insert("schema".into(), Value::from(if v2 { 2 } else { 1 }));
    body.insert("sources".into(), Value::Array(rows));
    if v2 {
        for k in SELECTION_KEYS {
            body.insert(k.to_string(), c[*k].clone());
        }
    }
    let payload = canonical(&Value::Object(body))?;
    publish(path, &payload)?;
    Ok(hex(&Sha256::digest(&payload)))
}

fn parse(data: &[u8]) -> R<Map<String, Value>> {
    let v = loads(data, "truncated")?;
    let Some(o) = v.as_object() else {
        return bad("schema");
    };
    let schema = match o.get("schema") {
        Some(s) if s.is_u64() || s.is_i64() => s.as_i64().unwrap_or(-1),
        _ => return bad("schema"),
    };
    let expected = match schema {
        1 => keys_with(RECEIPT_KEYS, false),
        2 => keys_with(RECEIPT_KEYS, true),
        _ => return bad("schema"),
    };
    if sorted_keys(o) != expected {
        return bad("schema");
    }
    match o["nonce"].as_str() {
        Some(n) if is_hex(n, 32) => {}
        _ => return bad("nonce"),
    }
    text(&o["cluster"], MAX_TEXT)?;
    job_id(&o["job_id"])?;
    text(&o["cpu_target"], MAX_TEXT)?;
    job_start(&o["job_start"])?;
    int(&o["footprint_inodes"], MAX_INODES)?;
    int(&o["margin_inodes"], MAX_INODES)?;
    abs_path(&o["prefix"])?;
    check_argv(&o["argv"])?;
    hex64(&o["list_sha256"])?;
    let Some(sources) = o["sources"].as_array() else {
        return bad("sources");
    };
    if sources.is_empty() || sources.len() > MAX_SOURCES {
        return bad("sources");
    }
    let optional = if schema == 2 {
        match str_list(&o["optional_source_paths"]) {
            Some(v) => v,
            None => return bad("optional-sources"),
        }
    } else {
        Vec::new()
    };
    let mut seen: Vec<String> = Vec::new();
    for row in sources {
        let Some(r) = row.as_object() else {
            return bad("sources");
        };
        if sorted_keys(r) != ["path", "sha256"] {
            return bad("sources");
        }
        let p = abs_path(&r["path"])?.to_string();
        if r["sha256"].is_null() {
            if schema != 2 || !optional.contains(&p) {
                return bad("sources");
            }
        } else {
            hex64(&r["sha256"])?;
        }
        seen.push(p);
    }
    let mut uniq = seen.clone();
    uniq.sort();
    uniq.dedup();
    if uniq.len() != seen.len() {
        return bad("sources");
    }
    if schema == 2 {
        check_selection(o, &seen)?;
    }
    if canonical(&v)? != data {
        return bad("canonical");
    }
    Ok(o.clone())
}

fn cmdline_digest(path: &str) -> R<String> {
    let fd = open_leaf(path)?;
    if !is_reg(&fstat(&fd)?) {
        return bad("type");
    }
    let mut blob = Vec::new();
    let mut buf = vec![0u8; READ_CHUNK];
    loop {
        let room = (MAX_JSON as usize + 1 - blob.len()).min(READ_CHUNK);
        let n = read_some(&fd, &mut buf[..room])?;
        if n == 0 {
            break;
        }
        blob.extend_from_slice(&buf[..n]);
        if blob.len() as u64 > MAX_JSON {
            return bad("size");
        }
    }
    let text = std::str::from_utf8(&blob).or_else(|_| bad("cmdline"))?;
    let mut found = None;
    for token in text.split_whitespace() {
        if let Some(d) = token.strip_prefix("kb.admission=") {
            if found.is_some() {
                return bad("digest");
            }
            found = Some(d.to_string());
        }
    }
    let Some(found) = found else {
        return bad("digest");
    };
    if !is_hex(&found, 64) {
        return bad("hash");
    }
    Ok(found)
}

/// Each binding's physical path still names the tree it named when sealed:
/// its deepest existing ancestor resolves to itself.
fn validate_view_bindings(rows: &[Value]) -> R<()> {
    for row in rows {
        let physical = row["physical"].as_str().unwrap_or_default();
        let mut current = std::path::PathBuf::from(physical);
        let mut tail: Vec<std::ffi::OsString> = Vec::new();
        loop {
            match std::fs::symlink_metadata(&current) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    tail.push(current.file_name().unwrap_or_default().to_os_string());
                    current = current
                        .parent()
                        .unwrap_or(std::path::Path::new("/"))
                        .to_path_buf();
                    continue;
                }
                Err(_) => return bad("binding-parent"),
                Ok(_) => {}
            }
            let resolved = std::fs::canonicalize(&current).or_else(|_| bad("binding-parent"))?;
            if !tail.is_empty() && !resolved.is_dir() {
                return bad("binding-parent");
            }
            let mut full = resolved;
            for t in tail.iter().rev() {
                full.push(t);
            }
            if full.as_os_str().as_bytes() != physical.as_bytes() {
                return bad("stale-binding");
            }
            break;
        }
    }
    Ok(())
}

/// Check the receipt at PATH against the digest on the kernel command line
/// at CMDLINE and against CONTEXT, rehashing every input.
pub fn validate(path: &str, context: &Value, cmdline: &str) -> R<Map<String, Value>> {
    let data = read_regular(path, MAX_JSON, true)?;
    if hex(&Sha256::digest(&data)) != cmdline_digest(cmdline)? {
        return bad("stale-digest");
    }
    let o = parse(&data)?;
    let sources = check_context(context)?;
    let c = context.as_object().expect("checked");
    for k in [
        "argv",
        "cluster",
        "cpu_target",
        "footprint_inodes",
        "job_id",
        "job_start",
        "margin_inodes",
        "prefix",
    ] {
        if o[k] != c[k] {
            return bad(&format!("stale-{k}"));
        }
    }
    let paths: Vec<String> = o["sources"]
        .as_array()
        .expect("parsed")
        .iter()
        .map(|r| r["path"].as_str().unwrap_or_default().to_string())
        .collect();
    if paths != sources {
        return bad("stale-sources");
    }
    let v2 = c.contains_key("optional_source_paths");
    if o["schema"].as_i64() != Some(if v2 { 2 } else { 1 }) {
        return bad("stale-schema");
    }
    let mut optional = Vec::new();
    if v2 {
        for k in SELECTION_KEYS {
            if o[*k] != c[*k] {
                return bad(&format!("stale-{k}"));
            }
        }
        validate_view_bindings(o["source_bindings"].as_array().expect("parsed"))?;
        optional = str_list(&o["optional_source_paths"]).unwrap_or_default();
    }
    if o["list_sha256"].as_str()
        != Some(hash_file(c["list_path"].as_str().unwrap_or_default())?.as_str())
    {
        return bad("stale-list");
    }
    for row in o["sources"].as_array().expect("parsed") {
        let p = row["path"].as_str().unwrap_or_default();
        if row["sha256"] != source_hash(p, optional.iter().any(|x| x == p))? {
            return bad("stale-source");
        }
    }
    Ok(o)
}

/// Read and check a context file.
pub fn read_context(path: &str) -> R<Value> {
    let blob = read_regular(path, MAX_JSON, false)?;
    if blob.is_empty() {
        return bad("context");
    }
    let v = loads(&blob, "context")?;
    check_context(&v)?;
    Ok(v)
}

/// The receipt for the phase this process is about to run: the context's
/// job, cluster, target and prefix are this job's, and its argv, list and
/// footprint are the ones named here.
pub fn validate_running(
    receipt: &str,
    context: &str,
    cmdline: &str,
    list: &str,
    footprint: u64,
    argv: &[String],
    env: &dyn Fn(&str) -> Option<String>,
) -> R<Map<String, Value>> {
    let c = read_context(context)?;
    int(&Value::from(footprint), MAX_INODES)?;
    let start: i64 = match env("SLURM_JOB_START_TIME").and_then(|s| s.trim().parse().ok()) {
        Some(s) => s,
        None => return bad("running-job_start"),
    };
    let opt = |k: &str| env(k).map_or(Value::Null, Value::String);
    let actual = [
        ("argv", Value::from(argv.to_vec())),
        ("cluster", opt("SLURM_CLUSTER_NAME")),
        ("cpu_target", opt("EESSI_SOFTWARE_SUBDIR_OVERRIDE")),
        ("footprint_inodes", Value::from(footprint)),
        ("job_id", opt("SLURM_JOB_ID")),
        ("job_start", Value::from(start)),
        ("list_path", Value::String(list.to_string())),
        ("prefix", opt("EESSI_SITE_SOFTWARE_PREFIX")),
    ];
    for (k, v) in actual {
        if c[k] != v {
            return bad(&format!("running-{k}"));
        }
    }
    validate(receipt, &c, cmdline)
}

/// `exec receipt ARGS`: the command line of the receipt tool.
///
/// - `freeze RECEIPT CONTEXT`: seal; print the digest.
/// - `check RECEIPT CMDLINE CONTEXT`: validate.
/// - `verify RECEIPT CMDLINE CONTEXT`: validate, then run the sealed argv.
/// - `check-running RECEIPT CMDLINE CONTEXT LIST FOOTPRINT ARGV...`.
pub fn main(args: &[String]) -> i32 {
    let r = (|| -> R<i32> {
        let a: Vec<&str> = args.iter().map(String::as_str).collect();
        match a.as_slice() {
            ["check-running", receipt, cmdline, context, list, footprint, argv @ ..]
                if !argv.is_empty() =>
            {
                let fp: u64 = footprint.parse().or_else(|_| bad("footprint"))?;
                let argv: Vec<String> = argv.iter().map(|s| s.to_string()).collect();
                validate_running(receipt, context, cmdline, list, fp, &argv, &|k| {
                    std::env::var(k).ok()
                })?;
                Ok(0)
            }
            ["freeze", receipt, context] => {
                let c = read_context(context)?;
                let digest = freeze(receipt, &c)?;
                crate::util::write_stdout_checked(format!("{digest}\n").as_bytes())
                    .or_else(|_| bad("write"))?;
                Ok(0)
            }
            ["check", receipt, cmdline, context] => {
                validate(receipt, &read_context(context)?, cmdline)?;
                Ok(0)
            }
            ["verify", receipt, cmdline, context] => {
                let o = validate(receipt, &read_context(context)?, cmdline)?;
                let argv = check_argv(&o["argv"])?;
                use std::os::unix::process::CommandExt;
                let e = std::process::Command::new(&argv[0]).args(&argv[1..]).exec();
                Err(Bad(format!("exec {}: {e}", argv[0])))
            }
            _ => bad("usage"),
        }
    })();
    match r {
        Ok(rc) => rc,
        Err(Bad(code)) => {
            let _ = writeln_stderr(&format!("receipt: {code}"));
            2
        }
    }
}

fn writeln_stderr(msg: &str) -> std::io::Result<()> {
    use std::io::Write;
    writeln!(std::io::stderr(), "{msg}")
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod tests {
    use super::*;

    #[test]
    fn canonical_json_matches_pythons_sorted_compact_ascii_form() {
        let v: Value = serde_json::json!({"b": [1, "é", "\u{1f600}"], "a": {"z": null, "y": true}, "c": "q\"\\\n\u{1}/"});
        assert_eq!(
            String::from_utf8(canonical(&v).unwrap()).unwrap(),
            "{\"a\":{\"y\":true,\"z\":null},\"b\":[1,\"\\u00e9\",\"\\ud83d\\ude00\"],\"c\":\"q\\\"\\\\\\n\\u0001/\"}\n"
        );
        assert!(canonical(&serde_json::json!(1.5)).is_err());
    }

    #[test]
    fn a_duplicate_key_is_refused() {
        assert_eq!(loads(br#"{"a":1,"a":2}"#, "x"), bad("duplicate"));
        assert_eq!(loads(br#"{"a":{"b":1,"b":1}}"#, "x"), bad("duplicate"));
        assert_eq!(loads(b"{", "x"), bad("x"));
        assert!(loads(br#"{"a":[1,{"b":2}]}"#, "x").is_ok());
    }

    #[test]
    fn a_path_is_absolute_and_already_normal() {
        for ok in ["/", "/a", "/a/b", "//a/b"] {
            assert!(normal_absolute(ok), "{ok}");
        }
        for no in ["", "a", "/a/", "/a//b", "/a/./b", "/a/../b", "///a", "/."] {
            assert!(!normal_absolute(no), "{no}");
        }
    }

    #[test]
    fn a_fifo_leaf_or_parent_refuses_without_waiting_for_a_writer() {
        let t = tempfile::tempdir().unwrap();
        let d = std::fs::canonicalize(t.path()).unwrap();
        let fifo = d.join("pipe");
        let c = std::ffi::CString::new(fifo.as_os_str().as_bytes()).unwrap();
        // SAFETY: a valid path.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        assert_eq!(hash_file(&fifo.display().to_string()), bad("type"));
        assert_eq!(
            hash_file(&fifo.join("child").display().to_string()),
            bad("path")
        );
    }

    #[test]
    fn the_kernel_command_line_is_read_to_its_end_whatever_its_size_says() {
        // procfs reports a size of 0; the digest is still read.
        assert_eq!(cmdline_digest("/proc/cmdline"), bad("digest"));
        let t = tempfile::tempdir().unwrap();
        let d = std::fs::canonicalize(t.path()).unwrap();
        let long = d.join("long");
        std::fs::write(&long, vec![b'x'; MAX_JSON as usize + 1]).unwrap();
        assert_eq!(cmdline_digest(&long.display().to_string()), bad("size"));
        let two = d.join("two");
        let digest = "a".repeat(64);
        std::fs::write(&two, format!("kb.admission={digest} kb.admission={digest}")).unwrap();
        assert_eq!(cmdline_digest(&two.display().to_string()), bad("digest"));
    }

    fn context(dir: &std::path::Path) -> Value {
        let p = |s: &str| dir.join(s).display().to_string();
        std::fs::write(dir.join("list"), "x.eb\n").unwrap();
        std::fs::write(dir.join("src"), "source\n").unwrap();
        serde_json::json!({
            "argv": ["/bin/true", "--list=x"], "cluster": "snellius", "cpu_target": "x86_64/intel/icelake",
            "footprint_inodes": 120000, "job_id": "29050001", "job_start": 1762732800,
            "list_path": p("list"), "margin_inodes": 100000, "prefix": "/sw/2026",
            "source_paths": [p("src"), p("absent")],
            "optional_source_paths": [p("absent")], "source_bindings": [],
        })
    }

    #[test]
    fn a_frozen_receipt_validates_until_an_input_changes() {
        let t = tempfile::tempdir().unwrap();
        let d = std::fs::canonicalize(t.path()).unwrap();
        let c = context(&d);
        let r = d.join("receipt.json").display().to_string();
        let digest = freeze(&r, &c).unwrap();
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&r).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let cmd = d.join("cmdline");
        std::fs::write(&cmd, format!("console=ttyS0 kb.admission={digest}\n")).unwrap();
        let cmd = cmd.display().to_string();
        let o = validate(&r, &c, &cmd).unwrap();
        assert_eq!(o["schema"], 2);
        assert!(o["sources"][1]["sha256"].is_null());
        std::fs::write(d.join("src"), "changed\n").unwrap();
        assert_eq!(
            validate(&r, &c, &cmd).unwrap_err(),
            Bad("stale-source".into())
        );
        std::fs::write(d.join("src"), "source\n").unwrap();
        std::fs::write(d.join("absent"), "now here\n").unwrap();
        assert_eq!(
            validate(&r, &c, &cmd).unwrap_err(),
            Bad("stale-source".into())
        );
        std::fs::remove_file(d.join("absent")).unwrap();
        std::fs::write(
            d.join("cmdline"),
            "kb.admission=".to_string() + &"0".repeat(64),
        )
        .unwrap();
        assert_eq!(
            validate(&r, &c, &cmd).unwrap_err(),
            Bad("stale-digest".into())
        );
    }

    #[test]
    fn the_running_phase_must_be_the_sealed_one() {
        let t = tempfile::tempdir().unwrap();
        let d = std::fs::canonicalize(t.path()).unwrap();
        let c = context(&d);
        let ctx = d.join("context.json");
        std::fs::write(&ctx, serde_json::to_vec(&c).unwrap()).unwrap();
        let r = d.join("receipt.json").display().to_string();
        let digest = freeze(&r, &c).unwrap();
        std::fs::write(d.join("cmdline"), format!("kb.admission={digest}")).unwrap();
        let env = |k: &str| {
            match k {
                "SLURM_JOB_START_TIME" => Some("1762732800"),
                "SLURM_CLUSTER_NAME" => Some("snellius"),
                "EESSI_SOFTWARE_SUBDIR_OVERRIDE" => Some("x86_64/intel/icelake"),
                "SLURM_JOB_ID" => Some("29050001"),
                "EESSI_SITE_SOFTWARE_PREFIX" => Some("/sw/2026"),
                _ => None,
            }
            .map(String::from)
        };
        let run = |argv: &[&str], fp: u64| {
            let argv: Vec<String> = argv.iter().map(|s| s.to_string()).collect();
            validate_running(
                &r,
                &ctx.display().to_string(),
                &d.join("cmdline").display().to_string(),
                &d.join("list").display().to_string(),
                fp,
                &argv,
                &env,
            )
        };
        assert!(run(&["/bin/true", "--list=x"], 120000).is_ok());
        assert_eq!(
            run(&["/bin/true"], 120000).unwrap_err(),
            Bad("running-argv".into())
        );
        assert_eq!(
            run(&["/bin/true", "--list=x"], 1).unwrap_err(),
            Bad("running-footprint_inodes".into())
        );
    }

    #[test]
    fn a_receipt_that_is_not_canonical_or_private_is_refused() {
        let t = tempfile::tempdir().unwrap();
        let d = std::fs::canonicalize(t.path()).unwrap();
        let c = context(&d);
        let r = d.join("receipt.json");
        let digest = freeze(&r.display().to_string(), &c).unwrap();
        let data = std::fs::read(&r).unwrap();
        assert_eq!(hex(&Sha256::digest(&data)), digest);
        let mut spaced = String::from_utf8(data.clone())
            .unwrap()
            .replacen(",", ", ", 1)
            .into_bytes();
        assert_eq!(parse(&spaced), bad("canonical"));
        spaced.clear();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&r, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            read_regular(&r.display().to_string(), MAX_JSON, true),
            bad("mode")
        );
        let link = d.join("link.json");
        std::os::unix::fs::symlink(&r, &link).unwrap();
        assert_eq!(
            read_regular(&link.display().to_string(), MAX_JSON, false),
            bad("symlink")
        );
    }
}
