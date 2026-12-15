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
