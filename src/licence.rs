//! `exec licence-apply`: the licence permissions of what one build list
//! line installed, set by eb-pipeline itself.
//!
//! The decision is the site's: a package on the licensed list either has a
//! Unix group, is at or above the version that enforces its own licence
//! (`below_version`), or is refused. A group line gets its group and loses
//! every permission of others on each of its version directories, its
//! parent gets the group and loses others' read and write (and execute,
//! unless an exempt version beside it has to stay reachable). Every build
//! log of a licensed line, in the install tree and in the log directory, is
//! closed to others: it carries the licence number on its compile lines.
//!
//! Groups are numeric: the site file gives each group's id, so no group
//! database of the node is read, and a static build on a node without the
//! site's directory service acts the same.

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::ffi::CString;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

/// A Unix group: its name, for messages, and its id, which is what is set.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Group {
    /// The group's name.
    pub name: String,
    /// The group's numeric id.
    pub gid: u32,
}

/// The site's licence configuration, as the step receives it.
#[derive(Debug, Clone, Default)]
pub struct Config {
    /// Package names that are licensed software.
    pub licensed: Vec<String>,
    /// Package name to its group.
    pub groups: BTreeMap<String, Group>,
    /// Package name to the first version that enforces its own licence.
    pub below: BTreeMap<String, String>,
}

/// What the site's configuration says about one package at one version.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Decision {
    /// Not on the licensed list.
    NotLicensed,
    /// At or above the threshold (the value), which enforces its own licence.
    Untouched(String),
    /// Restricted to this group.
    Group(Group),
    /// Licensed, and nothing restricts it.
    Refuse,
}

/// The decision for package `name` whose install directory, or the version
/// part of its easyconfig file name, is `verstr`.
pub fn decide(cfg: &Config, name: &str, verstr: &str) -> Decision {
    if !cfg.licensed.iter().any(|n| n == name) {
        return Decision::NotLicensed;
    }
    if let Some(t) = cfg.below.get(name) {
        if !group_applies(version_of_install(verstr), t) {
            return Decision::Untouched(t.clone());
        }
    }
    match cfg.groups.get(name) {
        Some(g) => Decision::Group(g.clone()),
        None => Decision::Refuse,
    }
}

/// `verstr` up to its first `-`: `5.4.4.pl2-VASPsol-VTST` gives `5.4.4.pl2`.
pub fn version_of_install(verstr: &str) -> &str {
    verstr.split('-').next().unwrap_or("")
}

/// Whether the group applies to `version` under `threshold`: always, unless
/// both are plain dotted numbers (with an optional `.plN`) and `version` is
/// not below `threshold`. A version that is not plain is never exempt.
pub fn group_applies(version: &str, threshold: &str) -> bool {
    threshold.is_empty()
        || version.is_empty()
        || !plain_version(version)
        || !plain_version(threshold)
        || version_lt(version, threshold)
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

/// `^(0|[1-9][0-9]*)([.](0|[1-9][0-9]*))*([.]pl[0-9]+)?$`
pub fn plain_version(v: &str) -> bool {
    let (body, _) = split_pl(v);
    body.split('.')
        .all(|c| digits(c) && (c == "0" || !c.starts_with('0')))
}

/// `v` without a trailing `.plN`, and the `N`.
fn split_pl(v: &str) -> (&str, Option<&str>) {
    if let Some(i) = v.rfind(".pl") {
        let n = &v[i + 3..];
        if digits(n) {
            return (&v[..i], Some(n));
        }
    }
    (v, None)
}

fn cmp_number(a: &str, b: &str) -> Ordering {
    let a = a.trim_start_matches('0');
    let b = b.trim_start_matches('0');
    a.len().cmp(&b.len()).then_with(|| a.cmp(b))
}

/// Whether `a` sorts before `b` as GNU `sort -V` orders two plain versions:
/// component by component, a proper prefix first, no patch level before
/// any, and the whole strings bytewise on a tie (`.pl02` and `.pl2`).
pub fn version_lt(a: &str, b: &str) -> bool {
    if a == b {
        return false;
    }
    let (ba, pa) = split_pl(a);
    let (bb, pb) = split_pl(b);
    let ca: Vec<&str> = ba.split('.').collect();
    let cb: Vec<&str> = bb.split('.').collect();
    for (x, y) in ca.iter().zip(&cb) {
        match cmp_number(x, y) {
            Ordering::Equal => {}
            o => return o == Ordering::Less,
        }
    }
    if ca.len() != cb.len() {
        return ca.len() < cb.len();
    }
    match (pa, pb) {
        (None, Some(_)) => true,
        (Some(_), None) => false,
        (Some(x), Some(y)) => match cmp_number(x, y) {
            Ordering::Equal => a < b,
            o => o == Ordering::Less,
        },
        (None, None) => a < b,
    }
}

/// The package name and the version part of an easyconfig file name, as
/// EasyBuild's file names are read: the name runs to the first `-` field
/// with a digit in it (`Gdk-Pixbuf-2.42.6-GCCcore-10.3.0.eb` gives
/// `Gdk-Pixbuf` and `2.42.6-GCCcore-10.3.0`); a name of two fields splits
/// at its dash whatever the second holds.
pub fn split_file_name(base: &str) -> (String, String) {
    let full = base.strip_suffix(".eb").unwrap_or(base);
    let mut parts: Vec<&str> = full.split('-').collect();
    if parts.len() > 1 && parts.last() == Some(&"") {
        parts.pop();
    }
    if parts.len() == 2 {
        return (parts[0].into(), parts[1].into());
    }
    let words: Vec<&str> = parts.iter().copied().filter(|p| !p.is_empty()).collect();
    let rest = |k: usize| words.get(k..).map(|w| w.join("-")).unwrap_or_default();
    let mut name = parts[0].to_string();
    for (k, e) in parts.iter().enumerate().skip(1) {
        if e.bytes().any(|b| b.is_ascii_digit()) {
            return (name, rest(k));
        }
        name.push('-');
        name.push_str(e);
    }
    (parts[0].into(), rest(1))
}

/// A single plain directory name: not empty, `.` or `..`, no `/`, no
/// leading `-`, and only `[A-Za-z0-9_.+-]` after a letter or digit.
pub fn is_plain_name(n: &str) -> bool {
    let mut b = n.bytes();
    match b.next() {
        Some(c) if c.is_ascii_alphanumeric() => {}
        _ => return false,
    }
    n != "." && n != ".." && b.all(|c| c.is_ascii_alphanumeric() || b"_.+-".contains(&c))
}

/// `KEY\s*=\s*['"](VALUE)['"]` at the start of `line`: the value and what
/// follows its closing quote.
fn quoted_assign<'a>(line: &'a str, key: &str) -> Option<(&'a str, &'a str)> {
    let rest = line.strip_prefix(key)?.trim_start();
    let rest = rest.strip_prefix('=')?.trim_start();
    let rest = rest.strip_prefix(['\'', '"'])?;
    let end = rest.find(['\'', '"'])?;
    Some((&rest[..end], &rest[end + 1..]))
}

/// `KEY\s*=` at the start of `line`.
fn assigns(line: &str, key: &str) -> bool {
    line.strip_prefix(key)
        .is_some_and(|r| r.trim_start().starts_with('='))
}

/// A literal quoted assignment, with nothing after it but a comment.
fn literal_assign<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    let (v, after) = quoted_assign(line, key)?;
    let after = after.trim_start();
    (after.is_empty() || after.starts_with('#')).then_some(v)
}

/// The name an easyconfig declares (`name = '...'`), from its first such line.
pub fn declared_name(text: &str) -> Option<String> {
    text.lines()
        .find_map(|l| quoted_assign(l, "name").map(|(v, _)| v.to_string()))
        .filter(|v| !v.is_empty())
}

/// `'KEY'\s*:\s*['"](VALUE)['"]` anywhere in `line`.
fn dict_value<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("'{key}'");
    let mut from = 0;
    while let Some(i) = line[from..].find(&pat) {
        let after = &line[from + i + pat.len()..];
        if let Some(r) = after.trim_start().strip_prefix(':') {
            if let Some(r) = r.trim_start().strip_prefix(['\'', '"']) {
                if let Some(end) = r.find(['\'', '"']) {
                    return Some(&r[..end]);
                }
            }
        }
        from += i + pat.len();
    }
    None
}

fn system_toolchain(line: &str) -> bool {
    let Some(r) = line.strip_prefix("toolchain") else {
        return false;
    };
    let Some(r) = r.trim_start().strip_prefix('=') else {
        return false;
    };
    let r = r.trim_start();
    let rest = if let Some(r) = r.strip_prefix("SYSTEM") {
        r
    } else if let Some(r) = r.strip_prefix("EASYCONFIG_CONSTANTS[") {
        // EASYCONFIG_CONSTANTS[?SYSTEM?]: one character either side.
        let mut c = r.chars();
        if c.next().is_none() {
            return false;
        }
        let Some(r) = c.as_str().strip_prefix("SYSTEM") else {
            return false;
        };
        let mut c = r.chars();
        if c.next().is_none() {
            return false;
        }
        let Some(r) = c.as_str().strip_prefix(']') else {
            return false;
        };
        r
    } else {
        return false;
    };
    let rest = rest.trim_start();
    rest.is_empty() || rest.starts_with('#')
}

/// The install directory EasyBuild composes for an easyconfig,
/// `VERSION[-TCNAME-TCVERSION]VERSIONSUFFIX`, when its text gives each part
/// as a literal; None when a part is not one.
pub fn composed_install_dir(text: &str) -> Option<String> {
    let lines: Vec<&str> = text.lines().collect();
    if !lines.iter().any(|l| literal_assign(l, "version").is_some()) {
        return None;
    }
    let version = lines
        .iter()
        .find_map(|l| quoted_assign(l, "version").map(|(v, _)| v))
        .filter(|v| !v.is_empty())?;
    let mut suffix = String::new();
    if lines.iter().any(|l| assigns(l, "versionsuffix")) {
        suffix = lines
            .iter()
            .find_map(|l| literal_assign(l, "versionsuffix"))?
            .to_string();
    }
    let mut tc: Option<(String, String)> = None;
    let tc_lines: Vec<&str> = lines
        .iter()
        .copied()
        .filter(|l| assigns(l, "toolchain"))
        .collect();
    if !tc_lines.is_empty() {
        if tc_lines.iter().any(|l| system_toolchain(l)) {
            tc = None;
        } else {
            let name = tc_lines
                .iter()
                .find_map(|l| dict_value(l, "name"))
                .unwrap_or("");
            let ver = tc_lines
                .iter()
                .find_map(|l| dict_value(l, "version"))
                .unwrap_or("");
            match name {
                "system" | "dummy" | "SYSTEM" | "DUMMY" => tc = None,
                "" => return None,
                _ if ver.is_empty() => return None,
                _ => tc = Some((name.into(), ver.into())),
            }
        }
    }
    let mut suffix = suffix.replace("%(version)s", version);
    if let Some(d) = declared_name(text) {
        suffix = suffix
            .replace("%(name)s", &d)
            .replace("%(namelower)s", &d.to_ascii_lowercase());
    }
    let whole = format!("{version}{suffix}");
    if whole.contains(['%', '{', '}']) {
        return None;
    }
    Some(match tc {
        None => whole,
        Some((n, v)) => format!("{version}-{n}-{v}{suffix}"),
    })
}

/// Why the directory a line installs into cannot be acted on.
#[derive(Debug, PartialEq, Eq)]
pub struct NotThisSoftware;

/// The directory under `root` that the line installs into: the declared
/// name when that holds this line's version and shares the group of the
/// file name's package, else the file name's package when it holds it,
/// else None. A name that is not one plain component, or a declared name
/// with another group, is refused.
pub fn install_dir_name(
    cfg: &Config,
    ec_name: &str,
    declared: Option<&str>,
    root: &Path,
    version: &str,
) -> Result<Option<String>, NotThisSoftware> {
    if declared.is_some_and(|d| !is_plain_name(d))
        || (!ec_name.is_empty() && !is_plain_name(ec_name))
    {
        return Err(NotThisSoftware);
    }
    let holds = |n: &str| {
        let d = root.join(n);
        if version.is_empty() {
            d
        } else {
            d.join(version)
        }
        .is_dir()
    };
    if let Some(d) = declared.filter(|d| holds(d)) {
        if d != ec_name
            && cfg.groups.get(d).map(|g| g.gid) != cfg.groups.get(ec_name).map(|g| g.gid)
        {
            return Err(NotThisSoftware);
        }
        return Ok(Some(d.to_string()));
    }
    Ok((!ec_name.is_empty() && holds(ec_name)).then(|| ec_name.to_string()))
}

// ------------------------------------------------------------ file system

fn cpath(p: &Path) -> io::Result<CString> {
    CString::new(p.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "a NUL in the path"))
}

fn check(r: libc::c_int) -> io::Result<()> {
    if r == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// Set the group of `p`, following it when it is a link (`chgrp G P`).
pub fn chgrp(p: &Path, gid: u32) -> io::Result<()> {
    let c = cpath(p)?;
    // SAFETY: a NUL-terminated path; -1 keeps the owner.
    check(unsafe { libc::chown(c.as_ptr(), u32::MAX, gid) })
}

fn lchgrp(p: &Path, gid: u32) -> io::Result<()> {
    let c = cpath(p)?;
    // SAFETY: a NUL-terminated path; -1 keeps the owner.
    check(unsafe { libc::lchown(c.as_ptr(), u32::MAX, gid) })
}

/// Set the group of `p` and everything under it without following any
/// link, `p` included (`chgrp -R G P`): a link's own group changes.
pub fn chgrp_tree(p: &Path, gid: u32) -> io::Result<()> {
    lchgrp(p, gid)?;
    let m = std::fs::symlink_metadata(p)?;
    if m.is_dir() {
        let mut first: Option<io::Error> = None;
        for e in std::fs::read_dir(p)? {
            if let Err(err) = e.and_then(|e| chgrp_tree(&e.path(), gid)) {
                first.get_or_insert(err);
            }
        }
        if let Some(err) = first {
            return Err(err);
        }
    }
    Ok(())
}

/// Clear the bits `clear` and set the bits `set` of others on `p`,
/// following a link, keeping setuid, setgid and sticky (`chmod o-.. P`).
pub fn chmod_other(p: &Path, clear: u32, set: u32) -> io::Result<()> {
    let m = std::fs::metadata(p)?;
    let mode = (m.mode() & 0o7777 & !clear) | set;
    let c = cpath(p)?;
    // SAFETY: a NUL-terminated path and a mode.
    check(unsafe { libc::chmod(c.as_ptr(), mode as libc::mode_t) })
}

/// `chmod -R o-rwx P`: `p` itself followed when it is a link, nothing
/// that is a link below it.
pub fn close_tree(p: &Path) -> io::Result<()> {
    chmod_other(p, 0o007, 0)?;
    if std::fs::metadata(p)?.is_dir() {
        close_below(p)?;
    }
    Ok(())
}

fn close_below(d: &Path) -> io::Result<()> {
    let mut first: Option<io::Error> = None;
    for e in std::fs::read_dir(d)? {
        let r = e.and_then(|e| {
            let m = std::fs::symlink_metadata(e.path())?;
            if m.file_type().is_symlink() {
                return Ok(());
            }
            chmod_other(&e.path(), 0o007, 0)?;
            if m.is_dir() {
                close_below(&e.path())?;
            }
            Ok(())
        });
        if let Err(err) = r {
            first.get_or_insert(err);
        }
    }
    first.map_or(Ok(()), Err)
}

/// Others' permission bits of `p` itself, a link's as `rwx`.
pub fn other_bits(p: &Path) -> Option<u32> {
    let m = std::fs::symlink_metadata(p).ok()?;
    Some(if m.file_type().is_symlink() {
        0o7
    } else {
        m.mode() & 0o7
    })
}

/// The group id of `p` itself.
fn group_of(p: &Path) -> Option<u32> {
    std::fs::symlink_metadata(p).ok().map(|m| m.gid())
}

/// The directories under `p`, links to directories included, by name.
fn dirs_under(p: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(p)
        .map(|r| {
            r.filter_map(Result::ok)
                .map(|e| e.path())
                .filter(|q| {
                    !q.file_name()
                        .is_some_and(|n| n.as_bytes().starts_with(b"."))
                        && q.is_dir()
                })
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    v
}

// ------------------------------------------------------------- the step

/// One build list line, as the step is given it.
#[derive(Debug, Clone)]
pub struct Line {
    /// The easyconfig as the line names it.
    pub easyconfig: String,
    /// The recipe file the line built from, when it is known.
    pub recipe: Option<PathBuf>,
    /// Whether the build succeeded.
    pub success: bool,
    /// The software root the line installed into.
    pub root: Option<PathBuf>,
    /// The line's log directory and its log stem.
    pub log_dir: PathBuf,
    /// The line's log stem.
    pub stem: String,
}

/// What the step did: its messages, in order, and the failures counted
/// against the line.
#[derive(Debug, Default)]
pub struct Report {
    /// Messages, one per line.
    pub out: Vec<String>,
    /// Each failure: its summary text.
    pub failures: Vec<String>,
}

impl Report {
    fn say(&mut self, s: impl Into<String>) {
        self.out.push(s.into());
    }
    fn fail(&mut self, why: impl Into<String>) {
        self.failures.push(why.into());
    }
}

/// Apply the site's licence permissions for `line`.
pub fn apply(cfg: &Config, line: &Line) -> Report {
    let mut r = Report::default();
    let base = line
        .easyconfig
        .rsplit('/')
        .next()
        .unwrap_or(&line.easyconfig)
        .to_string();
    let name = base.split('-').next().unwrap_or("").to_string();
    let (_, verstr) = split_file_name(&base);
    let recipe_text = line
        .recipe
        .as_deref()
        .and_then(|p| std::fs::read_to_string(p).ok());
    let shown = line
        .recipe
        .as_deref()
        .map_or(line.easyconfig.clone(), |p| p.display().to_string());

    let decision = decide(cfg, &name, &verstr);
    let (group, untouched) = match &decision {
        Decision::NotLicensed => {
            r.say(format!(
                "{name} is not licensed software. No Unix group will be set for this software."
            ));
            (None, false)
        }
        Decision::Untouched(t) => {
            r.say(format!(
                "{name}/{verstr} is at or above {t}, which enforces its own licence. Leaving its group and permissions alone."
            ));
            (None, true)
        }
        Decision::Group(g) => {
            r.say(format!(
                "{name} is licensed software. Unix group '{}' (gid {}) will be set for {name}/{verstr}",
                g.name, g.gid
            ));
            (Some(g.clone()), false)
        }
        Decision::Refuse => {
            r.say(format!(
                "ERROR: {name} is licensed and {verstr} is below the version that enforces its own licence, \
                 but no group is set for '{name}'. Refusing to install licensed software with nothing restricting access to it."
            ));
            r.fail("REFUSED: licensed software with nothing restricting it");
            close_line_logs(line, &mut r);
            return r;
        }
    };

    if group.is_some() || (untouched && line.success) {
        if let Some(root) = &line.root {
            permissions(
                cfg,
                line,
                &mut r,
                root,
                &name,
                &verstr,
                &shown,
                recipe_text.as_deref(),
                group.as_ref(),
                untouched,
            );
        } else if group.is_some() {
            r.say(format!(
                "ERROR: cannot tell which directory to restrict for {shown}: the line names no software root. \
                 Refusing to change any group or permissions rather than guessing."
            ));
            r.fail("FAILED: licensed, could not tell which directory to restrict");
        }
    }
    if decision != Decision::NotLicensed {
        close_line_logs(line, &mut r);
    }
    r
}

#[allow(clippy::too_many_arguments)]
fn permissions(
    cfg: &Config,
    line: &Line,
    r: &mut Report,
    root: &Path,
    name: &str,
    verstr: &str,
    shown: &str,
    recipe: Option<&str>,
    group: Option<&Group>,
    untouched: bool,
) {
    if !line.success {
        r.say(format!(
            "{shown} did not install cleanly, but it is licensed and EasyBuild leaves a failed build's \
             install directory in place. Applying the Unix group to whatever is there."
        ));
    }
    let declared = recipe.and_then(declared_name);
    let install_name = match install_dir_name(cfg, name, declared.as_deref(), root, verstr) {
        Err(NotThisSoftware) => {
            r.say(format!(
                "ERROR: {shown} declares a name that is not keyed to the same Unix group as '{name}', \
                 or is not a plain directory name at all. Refusing to touch anything. \
                 Fix the recipe's name parameter or its filename."
            ));
            r.fail("FAILED: declared name is not this software's directory");
            return;
        }
        Ok(Some(d)) => {
            if d != name {
                r.say(format!(
                    "{shown} installs into {}/{d} rather than under '{name}'; the permissions apply there.",
                    root.display()
                ));
            }
            d
        }
        Ok(None) => name.to_string(),
    };
    let parent = root.join(&install_name);

    if untouched {
        r.say(format!(
            "{name}/{verstr} enforces its own licence: nothing changes its group or its permissions."
        ));
        for d in dirs_under(&parent) {
            close_build_logs(&d, r);
        }
        if parent.is_dir() && std::fs::metadata(&parent).is_ok_and(|m| m.mode() & 0o001 == 0) {
            r.say(format!(
                "Adding traversal for others on {} so this installation can be reached without the Unix group.",
                parent.display()
            ));
            let _ = chmod_other(&parent, 0, 0o001);
        }
        return;
    }
    let Some(group) = group else {
        // Unlicensed and built: nothing of its own to restrict.
        return;
    };

    for d in dirs_under(&parent) {
        close_build_logs(&d, r);
    }
    let threshold = cfg.below.get(name);
    let exempt_sibling = threshold.is_some()
        && dirs_under(&parent).iter().any(|d| {
            matches!(
                decide(
                    cfg,
                    name,
                    &d.file_name().unwrap_or_default().to_string_lossy()
                ),
                Decision::Untouched(_)
            )
        });
    if parent.is_dir() {
        r.say(format!(
            "Changing group ownership for directory {}",
            parent.display()
        ));
        if let Err(e) = chgrp(&parent, group.gid) {
            r.say(format!(
                "ERROR: chgrp {} ({}) failed on the {install_name} directory: {e}",
                group.name, group.gid
            ));
            r.fail(format!(
                "FAILED: chgrp to {} failed on the parent",
                group.name
            ));
        }
        if exempt_sibling {
            r.say(format!(
                "{name} has an installation at or above {} that is not group-managed; keeping traversal \
                 on the parent (o-rw, o+x) so it stays reachable, and no read so others cannot list it.",
                threshold.map_or("", String::as_str)
            ));
            let _ = chmod_other(&parent, 0o006, 0o001);
        } else {
            let _ = chmod_other(&parent, 0o007, 0);
        }
    } else {
        r.say(format!(
            "ERROR: {} does not exist, so the Unix group '{}' could not be applied to {shown}.",
            parent.display(),
            group.name
        ));
        r.fail("FAILED: licensed, group could not be applied");
    }

    let line_version = version_of_install(verstr);
    let composed = recipe.and_then(composed_install_dir);
    let mut count = 0;
    let mut seen = false;
    for d in dirs_under(&parent) {
        let base = d
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .to_string();
        let dd = decide(cfg, name, &base);
        if !matches!(dd, Decision::Group(_)) {
            let why = match dd {
                Decision::Untouched(t) => format!("at or above {t}"),
                Decision::NotLicensed => "not licensed".into(),
                _ => "no group".into(),
            };
            r.say(format!("Leaving {base} alone ({why})."));
            continue;
        }
        count += 1;
        seen |= match &composed {
            Some(c) => &base == c,
            None => version_of_install(&base) == line_version,
        };
        if group_of(&d) == Some(group.gid) {
            r.say(format!(
                "Directory {} already has group {} set.",
                d.display(),
                group.name
            ));
        } else {
            r.say(format!(
                "Changing group ownership for directory {} (to {}).",
                d.display(),
                group.name
            ));
            if let Err(e) = chgrp_tree(&d, group.gid) {
                r.say(format!(
                    "ERROR: chgrp {} ({}) failed on {}: {e}. The installation is licensed and is not in the group that restricts it.",
                    group.name,
                    group.gid,
                    d.display()
                ));
                r.fail(format!("FAILED: chgrp to {} failed on {base}", group.name));
            }
        }
        if other_bits(&d) == Some(0) {
            r.say(format!(
                "Directory {} already has correct file permissions for others.",
                d.display()
            ));
        } else {
            r.say(format!("Closing {} to others (o-rwx).", d.display()));
            if let Err(e) = close_tree(&d) {
                r.say(format!(
                    "ERROR: o-rwx failed on {}, so a licensed installation is still readable by others: {e}",
                    d.display()
                ));
                r.fail(format!("FAILED: chmod o-rwx failed on {base}"));
            }
        }
    }
    let shown_parent = root.join(&install_name);
    if !line.success {
        if count == 0 {
            r.say(format!(
                "Nothing under {install_name} was group-managed, which is expected: {shown} did not install."
            ));
        }
    } else if count == 0 {
        r.say(format!(
            "ERROR: nothing under {} was group-managed, so the Unix group was applied to no installation at all for {shown}.",
            shown_parent.display()
        ));
        r.fail(format!(
            "FAILED: licensed, nothing under {install_name} was restricted"
        ));
    } else if !seen {
        let wanted = composed
            .clone()
            .unwrap_or_else(|| format!("version {line_version}"));
        r.say(format!(
            "ERROR: nothing under {} matches {wanted}, so the {count} directory(ies) restricted there are other builds \
             and not the one {shown} installed.",
            shown_parent.display()
        ));
        r.fail(format!(
            "FAILED: licensed, {wanted} not found under {install_name}"
        ));
    } else if !parent.join(verstr).is_dir() && composed.is_none() {
        r.say(format!(
            "Note: no directory named exactly {verstr} under {install_name}, but version {line_version} is there and was group-managed."
        ));
    }
}

/// Close `dir/easybuild`, the build logs EasyBuild copies into the
/// install tree, to others.
fn close_build_logs(dir: &Path, r: &mut Report) {
    let e = dir.join("easybuild");
    if !e.is_dir() || other_bits(&e) == Some(0) {
        return;
    }
    r.say(format!(
        "Closing {} to others: a licensed build's log carries the licence number on every compile line.",
        e.display()
    ));
    if let Err(err) = close_tree(&e) {
        r.say(format!(
            "ERROR: could not close {}, so the licence number is readable by anyone who can reach this installation: {err}",
            e.display()
        ));
        r.fail("FAILED: build log left readable in a licensed install");
    }
}

/// Close the line's own logs in the log directory to others: every file
/// `<stem>.*` and `easybuild-logs/<stem>`.
fn close_line_logs(line: &Line, r: &mut Report) {
    let mut paths: Vec<PathBuf> = std::fs::read_dir(&line.log_dir)
        .map(|it| {
            it.filter_map(Result::ok)
                .map(|e| e.path())
                .filter(|p| {
                    p.file_name().is_some_and(|n| {
                        n.as_bytes()
                            .starts_with(format!("{}.", line.stem).as_bytes())
                    }) && std::fs::symlink_metadata(p).is_ok_and(|m| m.is_file())
                })
                .collect()
        })
        .unwrap_or_default();
    paths.sort();
    let keep = line.log_dir.join("easybuild-logs").join(&line.stem);
    if std::fs::symlink_metadata(&keep).is_ok() {
        paths.push(keep);
    }
    for p in paths {
        if let Err(e) = close_tree(&p) {
            r.say(format!(
                "ERROR: could not close {} to others; it carries a licensed build's compile lines: {e}",
                p.display()
            ));
            r.fail("FAILED: licensed build log left readable in the log directory");
        }
    }
}

/// The software root EasyBuild installs a line into: its last
/// `--installpath-software=`, else EASYBUILD_INSTALLPATH_SOFTWARE, else
/// `software` under EASYBUILD_INSTALLPATH, from `var`.
pub fn software_root(options: &[String], var: &dyn Fn(&str) -> Option<String>) -> Option<PathBuf> {
    let from_line = options
        .iter()
        .filter_map(|o| o.strip_prefix("--installpath-software="))
        .next_back()
        .filter(|v| !v.is_empty());
    let root = match from_line {
        Some(v) => v.to_string(),
        None => match var("EASYBUILD_INSTALLPATH_SOFTWARE").filter(|v| !v.is_empty()) {
            Some(v) => v,
            None => format!(
                "{}/software",
                var("EASYBUILD_INSTALLPATH")
                    .filter(|v| !v.is_empty())?
                    .trim_end_matches('/')
            ),
        },
    };
    let root = root.trim_end_matches('/');
    (!root.is_empty()).then(|| PathBuf::from(root))
}

/// The recipe `file` names: itself when it is a path to a file, else the
/// first file of that name under `roots`, in EasyBuild's places first
/// (`ROOT/FILE`, `ROOT/l/NAME/FILE`, `ROOT/NAME/FILE`), then anywhere below.
pub fn find_recipe(file: &str, roots: &[String]) -> Option<PathBuf> {
    if file.contains('/') {
        let p = PathBuf::from(file);
        return p.is_file().then_some(p);
    }
    let (name, _) = split_file_name(file);
    let letter = name.chars().next()?.to_lowercase().to_string();
    for root in roots {
        let root = Path::new(root);
        for c in [
            root.join(file),
            root.join(&letter).join(&name).join(file),
            root.join(&name).join(file),
        ] {
            if c.is_file() {
                return Some(c);
            }
        }
    }
    roots.iter().find_map(|r| search(Path::new(r), file))
}

fn search(d: &Path, file: &str) -> Option<PathBuf> {
    let mut entries: Vec<PathBuf> = std::fs::read_dir(d)
        .ok()?
        .filter_map(Result::ok)
        .map(|e| e.path())
        .filter(|p| {
            !p.file_name()
                .is_some_and(|n| n.as_bytes().starts_with(b"."))
        })
        .collect();
    entries.sort();
    for p in &entries {
        let m = std::fs::symlink_metadata(p).ok()?;
        if m.is_file()
            && p.file_name()
                .is_some_and(|n| n.as_bytes() == file.as_bytes())
        {
            return Some(p.clone());
        }
    }
    entries
        .iter()
        .filter(|p| std::fs::symlink_metadata(p).is_ok_and(|m| m.is_dir()))
        .find_map(|p| search(p, file))
}

// --------------------------------------------------------- installed trees

/// What `check_installed` found under the software trees.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct InstalledCheck {
    /// Each installation or log that the site's configuration does not hold.
    pub problems: Vec<String>,
    /// Facts worth seeing that are no problem.
    pub notes: Vec<String>,
    /// One line per installation found as configured.
    pub ok: Vec<String>,
    /// Version directories looked at.
    pub checked: usize,
}

/// Others' bits as `ls` shows them.
fn rwx(bits: u32) -> String {
    [(4, 'r'), (2, 'w'), (1, 'x')]
        .iter()
        .map(|(b, c)| if bits & b != 0 { *c } else { '-' })
        .collect()
}

/// Whether the file at `p` holds `needle`, read in pieces so a large log is
/// never held whole.
pub fn file_contains(p: &Path, needle: &[u8]) -> io::Result<bool> {
    use std::io::Read;
    if needle.is_empty() {
        return Ok(true);
    }
    let mut f = std::fs::File::open(p)?;
    let mut buf = vec![0u8; 1 << 16];
    let keep = needle.len() - 1;
    let mut have = 0;
    loop {
        let n = f.read(&mut buf[have..])?;
        if n == 0 {
            return Ok(false);
        }
        have += n;
        if buf[..have].windows(needle.len()).any(|w| w == needle) {
            return Ok(true);
        }
        let from = have.saturating_sub(keep);
        buf.copy_within(from..have, 0);
        have -= from;
    }
}

/// Whether any regular file below `d`, links not followed, holds `needle`;
/// an error when one cannot be read.
fn tree_contains(d: &Path, needle: &[u8]) -> io::Result<bool> {
    for p in sorted_dir(d)? {
        let m = std::fs::symlink_metadata(&p)?;
        if m.is_dir() {
            if tree_contains(&p, needle)? {
                return Ok(true);
            }
        } else if m.is_file() && file_contains(&p, needle)? {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Regular files below `d`, links not followed; unreadable directories are
/// skipped.
fn files_below(d: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = sorted_dir(d) else { return };
    for p in entries {
        match std::fs::symlink_metadata(&p) {
            Ok(m) if m.is_dir() => files_below(&p, out),
            Ok(m) if m.is_file() => out.push(p),
            _ => {}
        }
    }
}

/// Whether `name` matches `pat`, where `*` stands for any run of bytes.
fn wildcard(pat: &[u8], name: &[u8]) -> bool {
    match pat.split_first() {
        None => name.is_empty(),
        Some((b'*', rest)) => (0..=name.len()).any(|i| wildcard(rest, &name[i..])),
        Some((c, rest)) => name.first() == Some(c) && wildcard(rest, &name[1..]),
    }
}

/// The directories an absolute `pattern` names, a `*` in a component
/// matching any name in that directory that does not start with `.`, in
/// sorted order.
pub fn expand_root(pattern: &str) -> Vec<PathBuf> {
    let mut found = vec![PathBuf::from("/")];
    for comp in pattern.split('/').filter(|c| !c.is_empty()) {
        let mut next = Vec::new();
        for base in &found {
            if !comp.contains('*') {
                next.push(base.join(comp));
                continue;
            }
            let Ok(entries) = sorted_dir(base) else {
                continue;
            };
            for p in entries {
                let n = p
                    .file_name()
                    .map(|n| n.as_bytes().to_vec())
                    .unwrap_or_default();
                if !n.starts_with(b".") && wildcard(comp.as_bytes(), &n) {
                    next.push(p);
                }
            }
        }
        found = next;
    }
    found.retain(|p| p.is_dir());
    found
}

/// Check what is installed under each software tree in `roots` against
/// `cfg`: each version directory of a package with a group carries that
/// group and nothing for others, unless it is at or above the package's
/// threshold; then its `bin/` has to hold the package's `evidence`, a
/// string the vendor's own licence check compiles in, or nothing restricts
/// it. A package directory is closed to others, or only traversable when
/// an exempt version below it has to stay reachable. `easybuild/` in a
/// version directory, and every log under the tree's sibling `logs` that
/// carries a licence number (`-DLICENSE=`), are closed to others. Version
/// directories are read through links; package directories and logs are
/// not. `group_names` names group ids for messages.
pub fn check_installed(
    cfg: &Config,
    evidence: &BTreeMap<String, String>,
    group_names: &BTreeMap<u32, String>,
    roots: &[PathBuf],
) -> InstalledCheck {
    let mut out = InstalledCheck::default();
    let gname = |gid: u32| {
        group_names
            .get(&gid)
            .cloned()
            .unwrap_or_else(|| gid.to_string())
    };
    let mut seen = std::collections::BTreeSet::new();
    let mut trees = Vec::new();
    for r in roots {
        let real = std::fs::canonicalize(r).unwrap_or_else(|_| r.clone());
        if real.is_dir() && seen.insert(real.clone()) {
            trees.push(real);
        }
    }
    for root in &trees {
        for (name, want) in &cfg.groups {
            let parent = root.join(name);
            let Ok(pm) = std::fs::symlink_metadata(&parent) else {
                continue;
            };
            if !pm.is_dir() {
                continue;
            }
            let threshold = cfg.below.get(name).map(String::as_str).unwrap_or("");
            let exempt = |verstr: &str| {
                !threshold.is_empty() && !group_applies(version_of_install(verstr), threshold)
            };
            let versions = dirs_under(&parent);
            let want_parent = if versions
                .iter()
                .any(|d| exempt(&d.file_name().unwrap_or_default().to_string_lossy()))
            {
                0o1
            } else {
                0
            };
            if pm.gid() != want.gid || pm.mode() & 0o7 != want_parent {
                out.problems.push(format!(
                    "parent {name}: group={} other={} (want group={} other={}) {}",
                    gname(pm.gid()),
                    rwx(pm.mode() & 0o7),
                    want.name,
                    rwx(want_parent),
                    parent.display()
                ));
            }
            for d in versions {
                out.checked += 1;
                let verstr = d
                    .file_name()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .into_owned();
                let Ok(m) = std::fs::metadata(&d) else {
                    continue;
                };
                let (gid, other) = (m.gid(), m.mode() & 0o7);
                let logs = d.join("easybuild");
                if let Ok(lm) = std::fs::symlink_metadata(&logs) {
                    if lm.is_dir() && lm.mode() & 0o7 != 0 {
                        out.problems.push(format!(
                            "logs {name} {verstr}: easybuild/ other={} (want ---) {}",
                            rwx(lm.mode() & 0o7),
                            logs.display()
                        ));
                    }
                }
                if exempt(&verstr) {
                    let Some(ev) = evidence.get(name) else {
                        out.problems.push(format!(
                            "exempt {name} {verstr}: group={} other={}, at or above {threshold} with no licences.evidence for {name}, so nothing can tell whether it enforces its own licence; add the evidence, or remove the threshold so the group applies {}",
                            gname(gid),
                            rwx(other),
                            d.display()
                        ));
                        continue;
                    };
                    if std::fs::read_dir(&d).is_ok_and(|mut r| r.next().is_none()) {
                        out.notes.push(format!(
                            "{name} {verstr}: nothing installed here; stale build directory"
                        ));
                        continue;
                    }
                    let bin = d.join("bin");
                    if !bin.is_dir() {
                        out.problems.push(format!(
                            "exempt {name} {verstr}: no bin/ to check for licence enforcement {}",
                            d.display()
                        ));
                        continue;
                    }
                    match tree_contains(&bin, ev.as_bytes()) {
                        Err(_) => out.notes.push(format!(
                            "{name} {verstr}: cannot read bin/ to check licence enforcement"
                        )),
                        Ok(true) => out.ok.push(format!(
                            "exempt {name} {verstr}: group={} other={} (enforces its own licence)",
                            gname(gid),
                            rwx(other)
                        )),
                        Ok(false) => out.problems.push(format!(
                            "exempt {name} {verstr}: group={} other={} NO LICENCE ENFORCEMENT: at or above the {name} threshold {threshold}, so no group is applied, and its binaries do not carry the vendor's licence check; restrict it under the group or remove it {}",
                            gname(gid),
                            rwx(other),
                            d.display()
                        )),
                    }
                    continue;
                }
                let version = version_of_install(&verstr);
                if !threshold.is_empty() && !plain_version(version) {
                    out.notes.push(format!(
                        "{name} {verstr}: version cannot be compared with {threshold}; treated as group-managed"
                    ));
                }
                if gid == want.gid && other == 0 {
                    out.ok.push(format!(
                        "group {name} {verstr}: group={} other=---",
                        want.name
                    ));
                } else {
                    out.problems.push(format!(
                        "group {name} {verstr}: group={} other={} (want group={} other=---) {}",
                        gname(gid),
                        rwx(other),
                        want.name,
                        d.display()
                    ));
                }
            }
        }
        let tree_logs = match root.file_name() {
            Some(n) if n == "software" => root.with_file_name("logs"),
            _ => continue,
        };
        let mut files = Vec::new();
        files_below(&tree_logs, &mut files);
        for f in files {
            let Ok(m) = std::fs::symlink_metadata(&f) else {
                continue;
            };
            if m.mode() & 0o7 != 0 && file_contains(&f, b"-DLICENSE=").unwrap_or(false) {
                out.problems.push(format!(
                    "logs {}: other={} (want ---) carries a licence number {}",
                    f.file_name().unwrap_or_default().to_string_lossy(),
                    rwx(m.mode() & 0o7),
                    f.display()
                ));
            }
        }
    }
    out
}

// ------------------------------------------------------------ recipe check

/// What a recipe at or above its package's threshold has to carry, in
/// itself or in a patch it applies, to enforce its own licence: the licence
/// key compiled in, the revocation list, and a link against OpenSSL.
const KEY_CHECK_ALL: [&str; 2] = ["-DLICENSE", "-DREVOKED_KEYS_PATH"];
const KEY_CHECK_ANY: [&str; 2] = ["-lcrypto", "-lssl"];

/// What `check_recipes` found in a recipe repository.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct RecipeCheck {
    /// Each recipe the licence step would leave unprotected, with the reason.
    pub problems: Vec<String>,
    /// Facts worth seeing that protect nothing less.
    pub notes: Vec<String>,
    /// Recipes the step restricts to a group.
    pub restricted: usize,
    /// Recipes at or above their threshold, which carry the key check.
    pub exempt: usize,
}

/// Check every easyconfig of a licensed package in `repo`
/// (`<letter>/<dir>/<file>.eb`) against `cfg`, as the licence step decides
/// for it: below its threshold it needs a group, and at or above it the
/// recipe or a patch it applies carries the key check. A recipe whose
/// declared `name`, the directory it installs into, has no group or another
/// one is a problem too. `exempt` names packages that deliberately have no
/// group. The package of a file is its name up to the first `-`, as the step
/// reads it.
pub fn check_recipes(cfg: &Config, exempt: &[String], repo: &Path) -> io::Result<RecipeCheck> {
    let mut by_name: BTreeMap<String, Vec<PathBuf>> = BTreeMap::new();
    for letter in sorted_dir(repo)? {
        let single = letter
            .file_name()
            .is_some_and(|n| n.len() == 1 && n.as_bytes()[0].is_ascii_lowercase());
        if !single || !letter.is_dir() {
            continue;
        }
        for dir in sorted_dir(&letter)? {
            if !dir.is_dir() {
                continue;
            }
            for f in sorted_dir(&dir)? {
                let Some(base) = f.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if base.ends_with(".eb") && f.is_file() {
                    let name = base.split('-').next().unwrap_or("").to_string();
                    by_name.entry(name).or_default().push(f);
                }
            }
        }
    }
    let mut out = RecipeCheck::default();
    let mut licensed = cfg.licensed.clone();
    licensed.sort();
    licensed.dedup();
    for name in &licensed {
        let Some(files) = by_name.get(name) else {
            out.notes.push(format!(
                "{name} is licensed and has no easyconfig in the repository"
            ));
            continue;
        };
        for f in files {
            let base = f.file_name().and_then(|n| n.to_str()).unwrap_or("");
            let text = std::fs::read_to_string(f)?;
            declared_name_problem(cfg, name, base, &text, &mut out);
            let (_, verstr) = split_file_name(base);
            match decide(cfg, name, &verstr) {
                Decision::Untouched(t) => {
                    out.exempt += 1;
                    let version = version_of_install(&verstr);
                    let applied = applied_patches(&text);
                    let orphans = orphan_patches(&text, &applied);
                    if !orphans.is_empty() {
                        out.problems.push(format!(
                            "{base}: names {} outside `patches`, so EasyBuild does not apply it; version {version} is at or above the {name} threshold {t}, so nothing else restricts it, and a licence patch dropped this way publishes an installation with no key check",
                            orphans.join(", ")
                        ));
                    }
                    let body = with_applied_patches(f, &text, &applied);
                    let mut missing: Vec<String> = KEY_CHECK_ALL
                        .iter()
                        .filter(|k| !body.contains(*k))
                        .map(|k| k.to_string())
                        .collect();
                    if !KEY_CHECK_ANY.iter().any(|k| body.contains(k)) {
                        missing.push(KEY_CHECK_ANY.join(" or "));
                    }
                    if !missing.is_empty() {
                        out.problems.push(format!(
                            "{base}: version {version} is at or above the {name} threshold {t}, so no group is applied, but the recipe and the patches it applies do not carry {}; it either enforces its own licence or the threshold is wrong",
                            missing.join(", ")
                        ));
                    }
                }
                Decision::Group(_) => out.restricted += 1,
                Decision::Refuse if exempt.contains(name) => out.notes.push(format!(
                    "{base}: {name} is exempt in licences.exempt and gets no group"
                )),
                Decision::Refuse => out.problems.push(format!(
                    "{base}: {name} is licensed, {} is below its threshold or it has none, and no group is set for it; nothing would restrict access to this installation",
                    version_of_install(&verstr)
                )),
                Decision::NotLicensed => {}
            }
        }
    }
    Ok(out)
}

/// The NBO7 shape: `NBO7-7.0.10-GCC-14.2.0.eb` declares `name = 'NBO'` and
/// installs into `NBO/`, while the step looks the group up under `NBO7`.
fn declared_name_problem(cfg: &Config, name: &str, base: &str, text: &str, out: &mut RecipeCheck) {
    let Some(inner) = declared_name(text).filter(|d| d != name) else {
        return;
    };
    let own = cfg.groups.get(name).map(|g| &g.name);
    match cfg.groups.get(&inner).map(|g| &g.name) {
        None => out.problems.push(format!(
            "{base}: the group is looked up under `{name}`, from the file name, but the recipe declares name = '{inner}', the directory it installs into, and `{inner}` has no group; add `{inner}` to licences.groups or rename the easyconfig"
        )),
        Some(g) if Some(g) != own => out.problems.push(format!(
            "{base}: the file name gives `{name}` (group {}), but the recipe declares name = '{inner}', whose group is {g}; that directory belongs to other licensed software, so fix the name or the file name",
            own.map_or("none", |s| s.as_str())
        )),
        Some(_) => out.notes.push(format!(
            "{base}: declares name = '{inner}' while its file name gives `{name}`; both have the same group, so the group lands on the right tree"
        )),
    }
}

fn sorted_dir(d: &Path) -> io::Result<Vec<PathBuf>> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(d)?
        .map(|e| e.map(|e| e.path()))
        .collect::<io::Result<_>>()?;
    v.sort();
    Ok(v)
}

/// The quoted strings ending in `.patch` in `s`.
fn quoted_patches(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = s;
    while let Some(i) = rest.find(['\'', '"']) {
        let q = rest.as_bytes()[i] as char;
        let after = &rest[i + 1..];
        let Some(j) = after.find(q) else { break };
        let word = &after[..j];
        if word.ends_with(".patch") && !word.contains(['\'', '"']) {
            out.push(word.to_string());
        }
        rest = &after[j + 1..];
    }
    out
}

/// The patches a recipe applies: the names in its `patches` list, with each
/// `#` comment removed first, so a commented-out name is not applied. A
/// `checksums` entry is no evidence that a patch is applied.
pub fn applied_patches(text: &str) -> Vec<String> {
    let mut lines = text.lines();
    let mut body = String::new();
    while let Some(l) = lines.next() {
        if !assigns(l, "patches") {
            continue;
        }
        let Some(open) = l.find('[') else { break };
        let first = &l[open + 1..];
        let first = first.split('#').next().unwrap_or("");
        if let Some(close) = first.find(']') {
            body.push_str(&first[..close]);
            break;
        }
        body.push_str(first);
        body.push('\n');
        for l in lines.by_ref() {
            if l.starts_with(']') {
                break;
            }
            body.push_str(l.split('#').next().unwrap_or(""));
            body.push('\n');
        }
        break;
    }
    quoted_patches(&body)
}

/// `%(version)s`, `%(version_major_minor)s`, `%(name)s` and `%(namelower)s`
/// in a patch name, from the recipe's own `version` and `name`.
fn resolve_templates(patch: &str, text: &str) -> String {
    let field = |k: &str| {
        text.lines()
            .find_map(|l| literal_assign(l, k).map(str::to_string))
    };
    let mut p = patch.to_string();
    if let Some(v) = field("version") {
        let mm: Vec<&str> = v.split('.').take(2).collect();
        p = p
            .replace("%(version)s", &v)
            .replace("%(version_major_minor)s", &mm.join("."));
    }
    if let Some(n) = field("name") {
        p = p
            .replace("%(name)s", &n)
            .replace("%(namelower)s", &n.to_lowercase());
    }
    p
}

/// Patch names the recipe mentions (a leftover checksum) and does not apply.
fn orphan_patches(text: &str, applied: &[String]) -> Vec<String> {
    let applied: std::collections::BTreeSet<String> =
        applied.iter().map(|p| resolve_templates(p, text)).collect();
    let mentioned: std::collections::BTreeSet<String> = quoted_patches(text)
        .iter()
        .map(|p| resolve_templates(p, text))
        .collect();
    mentioned.difference(&applied).cloned().collect()
}

/// The recipe and each patch it applies that lies beside it.
fn with_applied_patches(recipe: &Path, text: &str, applied: &[String]) -> String {
    let mut body = text.to_string();
    let dir = recipe.parent().unwrap_or(Path::new("."));
    for p in applied {
        for name in [p.clone(), resolve_templates(p, text)] {
            if let Ok(t) = std::fs::read_to_string(dir.join(&name)) {
                body.push('\n');
                body.push_str(&t);
                break;
            }
        }
    }
    body
}

#[cfg(test)]
mod tests {
    use super::*;

    fn recipe_cfg() -> Config {
        let g = |n: &str, gid| Group {
            name: n.into(),
            gid,
        };
        Config {
            licensed: vec!["VASP6".into(), "NBO7".into(), "Stata".into()],
            groups: BTreeMap::from([
                ("VASP6".into(), g("vasp6", 10)),
                ("NBO7".into(), g("nbo7", 11)),
                ("NBO".into(), g("nbo7", 11)),
            ]),
            below: BTreeMap::from([("VASP6".into(), "6.6.1".into())]),
        }
    }

    fn recipe_repo(files: &[(&str, &str)]) -> PathBuf {
        let root = std::env::temp_dir().join(format!(
            "ebp-recipes-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        for (path, text) in files {
            let p = root.join(path);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            crate::util::write_atomic(&p, text.as_bytes()).unwrap();
        }
        root
    }

    fn mode(p: &Path, m: u32) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(m)).unwrap();
    }

    fn installed_cfg(gid: u32) -> Config {
        Config {
            licensed: vec!["VASP6".into()],
            groups: BTreeMap::from([(
                "VASP6".into(),
                Group {
                    name: "vasp6".into(),
                    gid,
                },
            )]),
            below: BTreeMap::from([("VASP6".into(), "6.6.1".into())]),
        }
    }

    #[test]
    fn installed_trees_are_checked_as_the_step_leaves_them() {
        let tree = recipe_repo(&[
            ("2026/software/VASP6/6.5.1-foss-2026.1/bin/vasp_std", "x"),
            ("2026/software/VASP6/6.5.1-foss-2026.1/easybuild/log", "x"),
            (
                "2026/software/VASP6/6.6.1-foss-2026.1/bin/vasp_std",
                "/srv/revoked.txt",
            ),
            (
                "2026/software/VASP6/6.6.1.pl2-foss-2026.1/bin/vasp_std",
                "nothing",
            ),
            ("2026/logs/eb-VASP6.log", "mpif90 -DLICENSE=1234"),
            ("2026/logs/eb-zlib.log", "gcc -O2"),
        ]);
        let soft = tree.join("2026/software");
        let v = soft.join("VASP6");
        let own = std::fs::metadata(&v).unwrap().gid();
        std::fs::create_dir(v.join("6.7.0-empty")).unwrap();
        mode(&v.join("6.5.1-foss-2026.1"), 0o750);
        mode(&v.join("6.5.1-foss-2026.1/easybuild"), 0o755);
        mode(&v, 0o751);
        mode(&tree.join("2026/logs/eb-VASP6.log"), 0o644);
        mode(&tree.join("2026/logs/eb-zlib.log"), 0o644);
        let ev = BTreeMap::from([("VASP6".to_string(), "/srv/revoked.txt".to_string())]);
        let names = BTreeMap::from([(own, "mine".to_string())]);
        let r = check_installed(
            &installed_cfg(own),
            &ev,
            &names,
            &[soft.clone(), soft.join(".")],
        );
        std::fs::remove_dir_all(&tree).unwrap();
        assert_eq!(r.checked, 4);
        assert_eq!(r.problems.len(), 3, "{:#?}", r.problems);
        assert!(r.problems[0].starts_with("logs VASP6 6.5.1-foss-2026.1: easybuild/ other=r-x"));
        assert!(
            r.problems[1].contains("6.6.1.pl2-foss-2026.1")
                && r.problems[1].contains("NO LICENCE ENFORCEMENT")
        );
        assert!(r.problems[2].starts_with("logs eb-VASP6.log: other=r--"));
        assert_eq!(r.ok.len(), 2, "{:#?}", r.ok);
        assert!(r.ok[0].starts_with("group VASP6 6.5.1-foss-2026.1: group=vasp6"));
        assert!(r.ok[1].contains("enforces its own licence"));
        assert!(
            r.notes.iter().any(|n| n.contains("stale build directory")),
            "{:#?}",
            r.notes
        );
    }

    #[test]
    fn a_wrong_group_or_open_parent_is_a_problem() {
        let tree = recipe_repo(&[("s/software/VASP6/6.5.1/bin/vasp", "x")]);
        let soft = tree.join("s/software");
        let own = std::fs::metadata(&soft).unwrap().gid();
        mode(&soft.join("VASP6/6.5.1"), 0o755);
        mode(&soft.join("VASP6"), 0o755);
        let r = check_installed(
            &installed_cfg(own.wrapping_add(1)),
            &BTreeMap::new(),
            &BTreeMap::new(),
            &[soft],
        );
        std::fs::remove_dir_all(&tree).unwrap();
        assert_eq!(r.problems.len(), 2, "{:#?}", r.problems);
        assert!(
            r.problems[0].starts_with("parent VASP6:")
                && r.problems[0].contains("(want group=vasp6 other=---)")
        );
        assert!(
            r.problems[1].starts_with("group VASP6 6.5.1:") && r.problems[1].contains("other=r-x")
        );
    }

    #[test]
    fn an_exempt_version_without_evidence_is_a_problem() {
        let tree = recipe_repo(&[("software/VASP6/6.6.1/bin/vasp", "x")]);
        let own = std::fs::metadata(tree.join("software")).unwrap().gid();
        mode(&tree.join("software/VASP6"), 0o751);
        let r = check_installed(
            &installed_cfg(own),
            &BTreeMap::new(),
            &BTreeMap::new(),
            &[tree.join("software")],
        );
        std::fs::remove_dir_all(&tree).unwrap();
        assert_eq!(r.problems.len(), 1, "{:#?}", r.problems);
        assert!(r.problems[0].contains("no licences.evidence for VASP6"));
    }

    #[test]
    fn file_contains_finds_a_needle_across_reads() {
        let tree = recipe_repo(&[]);
        std::fs::create_dir_all(&tree).unwrap();
        let p = tree.join("big");
        let mut body = vec![b'a'; (1 << 16) - 3];
        body.extend_from_slice(b"-DLICENSE=9");
        crate::util::write_atomic(&p, &body).unwrap();
        assert!(file_contains(&p, b"-DLICENSE=").unwrap());
        assert!(!file_contains(&p, b"-DREVOKED").unwrap());
        std::fs::remove_dir_all(&tree).unwrap();
    }

    #[test]
    fn root_patterns_expand_per_component() {
        let tree = recipe_repo(&[
            ("arch/A/EB/2026/software/x", ""),
            ("arch/B/EB/2026/software/x", ""),
            ("arch/.hidden/EB/2026/software/x", ""),
            ("arch/C/EB/2025/software/x", ""),
        ]);
        let pat = format!("{}/arch/*/EB/2026/soft*", tree.display());
        let got = expand_root(&pat);
        std::fs::remove_dir_all(&tree).unwrap();
        assert_eq!(
            got,
            [
                tree.join("arch/A/EB/2026/software"),
                tree.join("arch/B/EB/2026/software")
            ]
        );
        assert!(wildcard(b"*a*b", b"xaab") && !wildcard(b"a*", b"ba"));
    }

    const KEYED: &str = "name = 'VASP6'\nversion = '6.6.1'\npatches = ['VASP6-%(version)s_licence.patch']\nchecksums = ['VASP6-6.6.1_licence.patch']\n";
    const LICENCE_PATCH: &str =
        "+CPP_OPTIONS += -DLICENSE -DREVOKED_KEYS_PATH\n+LLIBS += -lcrypto\n";

    #[test]
    fn a_covered_repository_has_no_problem() {
        let repo = recipe_repo(&[
            (
                "v/VASP6/VASP6-6.5.1-foss-2026.1.eb",
                "name = 'VASP6'\nversion = '6.5.1'\n",
            ),
            ("v/VASP6/VASP6-6.6.1-foss-2026.1.eb", KEYED),
            ("v/VASP6/VASP6-6.6.1_licence.patch", LICENCE_PATCH),
            (
                "n/NBO/NBO7-7.0.10-GCC-15.2.0.eb",
                "name = 'NBO'\nversion = '7.0.10'\n",
            ),
        ]);
        let r = check_recipes(&recipe_cfg(), &[], &repo).unwrap();
        std::fs::remove_dir_all(&repo).unwrap();
        assert!(r.problems.is_empty(), "{:?}", r.problems);
        assert_eq!((r.restricted, r.exempt), (2, 1));
        assert!(r.notes.iter().any(|n| n.contains("Stata")), "{:?}", r.notes);
        assert!(
            r.notes.iter().any(|n| n.contains("name = 'NBO'")),
            "{:?}",
            r.notes
        );
    }

    #[test]
    fn an_exempt_version_without_the_key_check_is_a_problem() {
        let repo = recipe_repo(&[(
            "v/VASP6/VASP6-6.6.1-foss-2026.1.eb",
            "name = 'VASP6'\nversion = '6.6.1'\n",
        )]);
        let r = check_recipes(&recipe_cfg(), &[], &repo).unwrap();
        std::fs::remove_dir_all(&repo).unwrap();
        assert_eq!(r.problems.len(), 1, "{:?}", r.problems);
        assert!(r.problems[0].contains("-DLICENSE, -DREVOKED_KEYS_PATH, -lcrypto or -lssl"));
    }

    #[test]
    fn a_patch_named_only_in_checksums_is_not_applied() {
        let dropped = "name = 'VASP6'\nversion = '6.6.1'\npatches = [\n    # 'VASP6-%(version)s_licence.patch',\n]\nchecksums = ['VASP6-6.6.1_licence.patch']\n";
        let repo = recipe_repo(&[
            ("v/VASP6/VASP6-6.6.1-foss-2026.1.eb", dropped),
            ("v/VASP6/VASP6-6.6.1_licence.patch", LICENCE_PATCH),
        ]);
        let r = check_recipes(&recipe_cfg(), &[], &repo).unwrap();
        std::fs::remove_dir_all(&repo).unwrap();
        assert_eq!(r.problems.len(), 2, "{:?}", r.problems);
        assert!(r.problems[0].contains("outside `patches`"));
        assert!(r.problems[1].contains("do not carry"));
    }

    #[test]
    fn a_declared_name_without_the_group_is_a_problem() {
        let mut cfg = recipe_cfg();
        cfg.groups.remove("NBO");
        let repo = recipe_repo(&[("n/NBO/NBO7-7.0.10-GCC-15.2.0.eb", "name = 'NBO'\n")]);
        let r = check_recipes(&cfg, &[], &repo).unwrap();
        std::fs::remove_dir_all(&repo).unwrap();
        assert_eq!(r.problems.len(), 1, "{:?}", r.problems);
        assert!(r.problems[0].contains("`NBO` has no group"));
    }

    #[test]
    fn a_licensed_recipe_below_its_threshold_needs_a_group() {
        let mut cfg = recipe_cfg();
        cfg.groups.remove("VASP6");
        let repo = recipe_repo(&[
            ("v/VASP6/VASP6-6.5.1-foss-2026.1.eb", "name = 'VASP6'\n"),
            ("v/VASP6/VASP6-2023a.eb", "name = 'VASP6'\n"),
        ]);
        let r = check_recipes(&cfg, &[], &repo).unwrap();
        assert_eq!(r.problems.len(), 2, "{:?}", r.problems);
        let exempted = check_recipes(&cfg, &["VASP6".into()], &repo).unwrap();
        std::fs::remove_dir_all(&repo).unwrap();
        assert!(exempted.problems.is_empty(), "{:?}", exempted.problems);
    }

    #[test]
    fn applied_patches_reads_only_the_patches_list() {
        let t = "patches = ['a.patch', ('b.patch', 1)]  # 'c.patch'\nchecksums = ['d.patch']\n";
        assert_eq!(applied_patches(t), ["a.patch", "b.patch"]);
        let t = "patches = [\n    'a.patch',  # 'x.patch'\n    # 'b.patch',\n    {'name': 'c.patch'},\n]\n";
        assert_eq!(applied_patches(t), ["a.patch", "c.patch"]);
        assert!(applied_patches("checksums = ['a.patch']\n").is_empty());
    }

    #[test]
    fn versions_order_as_sort_v_does() {
        for (a, b) in [
            ("6.5.1", "6.6.1"),
            ("6.9.0", "6.10.0"),
            ("5.4.4", "5.4.4.pl2"),
            ("6.6.1", "6.6.1.pl2"),
            ("6.6.1.pl2", "6.6.1.1"),
            ("6.6.pl1", "6.6.1"),
            ("6.6.1.pl02", "6.6.1.pl2"),
        ] {
            assert!(version_lt(a, b), "{a} < {b}");
            assert!(!version_lt(b, a), "not {b} < {a}");
        }
        assert!(!version_lt("6.6.1", "6.6.1"));
    }

    #[test]
    fn only_plain_versions_are_ever_exempt() {
        for v in ["6.06.1", "2023a", "v1806", "git", "6.6.1rc1", ""] {
            assert!(group_applies(v, "6.6.1"), "{v}");
        }
        assert!(!group_applies("6.6.1", "6.6.1"));
        assert!(!group_applies("6.6.1.pl2", "6.6.1"));
        assert!(group_applies("6.5.1", "6.6.1"));
        assert!(group_applies("6.6.1", "6.6.x"));
    }

    #[test]
    fn file_names_split_as_easybuild_names_them() {
        for (f, n, v) in [
            (
                "RELION-3.1.0-intelcuda-2020a.eb",
                "RELION",
                "3.1.0-intelcuda-2020a",
            ),
            (
                "Gdk-Pixbuf-2.42.6-GCCcore-10.3.0.eb",
                "Gdk-Pixbuf",
                "2.42.6-GCCcore-10.3.0",
            ),
            (
                "OpenFOAM-v1806-foss-2018b.eb",
                "OpenFOAM",
                "v1806-foss-2018b",
            ),
            ("remotevis-git.eb", "remotevis", "git"),
            ("foo-bar-baz.eb", "foo", "bar-baz"),
            (
                "VASP6-6.6.1.pl2-foss-2025a.eb",
                "VASP6",
                "6.6.1.pl2-foss-2025a",
            ),
            ("foo.eb", "foo", ""),
        ] {
            assert_eq!(split_file_name(f), (n.to_string(), v.to_string()), "{f}");
        }
    }

    #[test]
    fn plain_names_are_one_component() {
        for n in ["NBO", "VASP6", "Gdk-Pixbuf", "a.b+c_d"] {
            assert!(is_plain_name(n), "{n}");
        }
        for n in ["", ".", "..", "-x", "a/b", "/abs", ".hidden", "a b"] {
            assert!(!is_plain_name(n), "{n}");
        }
    }

    #[test]
    fn the_composed_directory_follows_the_recipe() {
        let nbo = "name = 'NBO'\nversion = '7.0.10'\n\ntoolchain = {'name': 'GCC', 'version': '14.2.0'}\n";
        assert_eq!(
            composed_install_dir(nbo).as_deref(),
            Some("7.0.10-GCC-14.2.0")
        );
        assert_eq!(declared_name(nbo).as_deref(), Some("NBO"));
        let sfx = "name = 'VASP6'\nversion = '6.4.3'\nversionsuffix = '-VASPsol-VTST'\ntoolchain = {'name': 'foss', 'version': '2024a'}\n";
        assert_eq!(
            composed_install_dir(sfx).as_deref(),
            Some("6.4.3-foss-2024a-VASPsol-VTST")
        );
        let sys = "name = 'X'\nversion = '1.0'  # c\ntoolchain = SYSTEM\nversionsuffix = '-%(namelower)s'\n";
        assert_eq!(composed_install_dir(sys).as_deref(), Some("1.0-x"));
        let consts = "name = 'X'\nversion = '1.0'\ntoolchain = EASYCONFIG_CONSTANTS['SYSTEM']\n";
        assert_eq!(composed_install_dir(consts).as_deref(), Some("1.0"));
        // A part that is not a literal declines.
        assert_eq!(
            composed_install_dir("version = '1.0'\nversionsuffix = local_suffix\n"),
            None
        );
        assert_eq!(composed_install_dir("version = local_v\n"), None);
        assert_eq!(
            composed_install_dir("version = '1.0'\ntoolchain = {'name': 'foss'}\n"),
            None
        );
        assert_eq!(
            composed_install_dir("version = '1.0'\nversionsuffix = '-%(pyshortver)s'\n"),
            None
        );
    }

    #[test]
    fn the_root_is_easybuilds() {
        let env = |k: &str| match k {
            "EASYBUILD_INSTALLPATH" => Some("/sw/x/".to_string()),
            _ => None,
        };
        assert_eq!(
            software_root(&[], &env),
            Some(PathBuf::from("/sw/x/software"))
        );
        let opts = vec![
            "--installpath-software=/a/".to_string(),
            "--installpath-software=/b/".to_string(),
        ];
        assert_eq!(software_root(&opts, &env), Some(PathBuf::from("/b")));
        assert_eq!(software_root(&[], &|_| None), None);
    }
}

/// The step's arguments.
#[derive(Debug, Clone, Default)]
pub struct StepArgs {
    /// The easyconfig as the line names it.
    pub easyconfig: String,
    /// The easyconfig `eb` ran, when it is a path.
    pub recipe: Option<PathBuf>,
    /// The line's build status, `success` or another word.
    pub status: String,
    /// The options of the line `eb` ran.
    pub options: Vec<String>,
    /// The line's log directory.
    pub log_dir: PathBuf,
    /// The line's log stem.
    pub stem: String,
    /// `NAME` of each licensed package.
    pub licensed: Vec<String>,
    /// `NAME=GROUP:GID` of each package with a group.
    pub groups: Vec<String>,
    /// `NAME=VERSION` of each threshold.
    pub below: Vec<String>,
    /// Look the recipe up on the robot paths of `eb --show-config`.
    pub robot_paths_from_eb: bool,
}

fn parse_config(a: &StepArgs) -> Result<Config, String> {
    let mut cfg = Config {
        licensed: a.licensed.clone(),
        ..Config::default()
    };
    for g in &a.groups {
        let parsed = g.split_once('=').and_then(|(n, rest)| {
            let (gn, gid) = rest.rsplit_once(':')?;
            Some((n, gn, gid.parse::<u32>().ok()?))
        });
        let Some((n, gn, gid)) = parsed.filter(|(n, gn, _)| !n.is_empty() && !gn.is_empty()) else {
            return Err(format!("--group {g}: expected NAME=GROUP:GID"));
        };
        cfg.groups.insert(
            n.into(),
            Group {
                name: gn.into(),
                gid,
            },
        );
    }
    for b in &a.below {
        let Some((n, v)) = b
            .split_once('=')
            .filter(|(n, v)| !n.is_empty() && !v.is_empty())
        else {
            return Err(format!("--below {b}: expected NAME=VERSION"));
        };
        cfg.below.insert(n.into(), v.into());
    }
    Ok(cfg)
}

/// `exec licence-apply`: 0 when nothing counts against the line, 1 when
/// something does, 78 for arguments it cannot use.
pub fn step(a: &StepArgs) -> i32 {
    let cfg = match parse_config(a) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("eb-pipeline: {e}");
            return crate::exit::REFUSED;
        }
    };
    let base = a.easyconfig.rsplit('/').next().unwrap_or(&a.easyconfig);
    let mut recipe = a.recipe.clone().filter(|p| p.is_file());
    if recipe.is_none() {
        recipe = find_recipe(&a.easyconfig, &[]);
    }
    if recipe.is_none() && a.robot_paths_from_eb {
        match crate::exec::eb_robot_paths() {
            Ok(roots) => recipe = find_recipe(base, &roots),
            Err(e) => println!("note: {e}; the recipe's declared name is not read"),
        }
    }
    let line = Line {
        easyconfig: a.easyconfig.clone(),
        recipe,
        success: a.status == "success",
        root: software_root(&a.options, &|k| std::env::var(k).ok()),
        log_dir: a.log_dir.clone(),
        stem: a.stem.clone(),
    };
    let r = apply(&cfg, &line);
    for l in &r.out {
        println!("{l}");
    }
    for f in &r.failures {
        println!("licence: {f}");
    }
    i32::from(!r.failures.is_empty())
}
