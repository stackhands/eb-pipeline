//! Loading and validating site files.

use crate::exit::Fail;
use crate::resolve::Scope;
use crate::schema::*;
use crate::util::{parse_version, read_text_file, split_args};
use serde::de::{self, Deserializer, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::path::Path;

/// Parse a site file from text. Unknown keys and type errors are usage errors.
pub fn parse(text: &str) -> Result<Site, Fail> {
    toml::from_str::<Site>(text).map_err(|e| Fail::usage(format!("invalid site file: {e}")))
}

/// Read and parse a site file, then apply the `EB_PIPELINE__*` overrides
/// from the environment (see [`parse_with_overrides`]).
pub fn load(path: &Path) -> Result<Site, Fail> {
    load_for(path, None)
}

/// [`load`] for one build type: `[build_types.NAME]` of the file applies
/// first (see [`parse_for`]).
pub fn load_for(path: &Path, build_type: Option<&str>) -> Result<Site, Fail> {
    let text = read_text_file(path)
        .map_err(|e| Fail::usage(format!("cannot read {}: {e}", path.display())))?;
    let mut vars = Vec::new();
    for (name, value) in std::env::vars_os() {
        let Ok(name) = name.into_string() else {
            continue;
        };
        if !name.starts_with(OVERRIDE_PREFIX) {
            continue;
        }
        let value = value.into_string().map_err(|_| {
            Fail::usage(format!(
                "{name}: an environment override must be valid UTF-8"
            ))
        })?;
        vars.push((name, value));
    }
    parse_for(&text, &vars, build_type)
}

/// Prefix of an environment variable that overrides one site file value.
pub const OVERRIDE_PREFIX: &str = "EB_PIPELINE__";

/// Parse a site file and set one value per `(name, value)` pair over it.
///
/// `EB_PIPELINE__FILESYSTEMS__SCRATCH=/scratch/x` sets `filesystems.scratch`:
/// the name after the prefix is split on `__` and each part lowercased. The
/// value is read as a TOML value (`true`, `16`, `["a", "b"]`, `"16"`) and
/// taken as a string when it does not parse as one. Missing tables are
/// created. A path through an array of tables (`targets`) is refused, so
/// per-target values stay in the file. The result is checked by the same
/// schema as the file, so an unknown key or a wrong type is a usage error.
/// Pairs apply in name order, so the outcome does not depend on the order of
/// the environment. An integer keeps the range of its schema field, including
/// a value past the signed 64-bit maximum.
///
/// `site.env_overrides` of the file, as written, decides which names count:
/// `all` by default, `none`, or the listed keys. A pair it does not allow is
/// a usage error that names the variable, and nothing is applied.
pub fn parse_with_overrides(text: &str, vars: &[(String, String)]) -> Result<Site, Fail> {
    parse_for(text, vars, None)
}

/// [`parse_with_overrides`] for one build type.
///
/// With `build_type` NAME and a `[build_types.NAME]` table in the file, its
/// `install_root` and `set` apply before the variables. When the result's
/// `filesystems.configs_repo` differs from the file's, every value that names
/// the file's one or a path inside it, whole or as one part of a
/// colon-separated list, names the new one: the same tree is the shard phase's recipes and the head of a
/// robot path. Last, no value may hold a `refuse_text` entry of the build
/// type. A build type the file has no table for changes nothing.
pub fn parse_for(
    text: &str,
    vars: &[(String, String)],
    build_type: Option<&str>,
) -> Result<Site, Fail> {
    if vars.is_empty() && build_type.is_none() {
        return parse(text);
    }
    // `toml::Value` stores an integer as `i64`. A site field of type `u64`
    // accepts a larger value, and that value has to survive the round trip.
    let mut table: BTreeMap<String, Node> =
        toml::from_str(text).map_err(|e| Fail::usage(format!("invalid site file: {e}")))?;
    let repo = configs_repo(&table);
    let refuse_text = match build_type {
        Some(name) => apply_build_type(&mut table, name)?,
        None => Vec::new(),
    };
    apply_overrides(&mut table, vars)?;
    if let (Some(old), Some(new)) = (repo, configs_repo(&table)) {
        if old != new {
            // Another node reads the tree too, so it gets the physical path:
            // a link such as /home may resolve differently there, and
            // eb-staged-rebuild and the route refuse a path through one.
            let physical = std::fs::canonicalize(&new).map_err(|e| {
                Fail::usage(format!(
                    "filesystems.configs_repo: cannot resolve {new}: {e}"
                ))
            })?;
            let physical = physical.to_str().ok_or_else(|| {
                Fail::usage(format!(
                    "filesystems.configs_repo: {new} resolves to a path that is not UTF-8"
                ))
            })?;
            if let Some(Node::Table(f)) = table.get_mut("filesystems") {
                f.insert("configs_repo".into(), Node::String(physical.to_string()));
            }
            rebase(&mut table, &old, physical);
        }
    }
    for t in refuse_text.iter().filter(|t| !t.is_empty()) {
        if let Some(key) = find_text(&table, t) {
            return Err(Fail::usage(format!(
                "build_types.{}.refuse_text: `{key}` still holds `{t}`",
                build_type.unwrap_or_default()
            )));
        }
    }
    let rendered = toml::to_string(&table)
        .map_err(|e| Fail::usage(format!("invalid site file after its overrides: {e}")))?;
    toml::from_str(&rendered)
        .map_err(|e| Fail::usage(format!("invalid site file after its overrides: {e}")))
}

/// `filesystems.configs_repo` of a table, when it is a string.
fn configs_repo(table: &BTreeMap<String, Node>) -> Option<String> {
    match table.get("filesystems") {
        Some(Node::Table(f)) => match f.get("configs_repo") {
            Some(Node::String(s)) => Some(s.clone()),
            _ => None,
        },
        _ => None,
    }
}

/// Apply `[build_types.NAME]` of the table to it, and return its
/// `refuse_text`.
fn apply_build_type(table: &mut BTreeMap<String, Node>, name: &str) -> Result<Vec<String>, Fail> {
    let node = match table.get("build_types") {
        Some(Node::Table(t)) => t.get(name),
        _ => None,
    };
    let Some(node) = node else {
        return Ok(Vec::new());
    };
    let bad = |e: &dyn fmt::Display| Fail::usage(format!("build_types.{name}: {e}"));
    let rendered = toml::to_string(node).map_err(|e| bad(&e))?;
    let bt: SiteBuildType = toml::from_str(&rendered).map_err(|e| bad(&e))?;
    if let Some(root) = &bt.install_root {
        let root = Node::String(root.clone());
        if let Some(Node::Table(f)) = table.get_mut("filesystems") {
            f.insert("install_root".into(), root.clone());
        }
        if let Some(Node::Array(targets)) = table.get_mut("targets") {
            for t in targets.iter_mut() {
                let Node::Table(t) = t else { continue };
                for key in ["site_prefix", "software_root", "modules_root"] {
                    if let Some(v) = t.get_mut(key) {
                        *v = root.clone();
                    }
                }
                if let Some(Node::Table(p)) = t.get_mut("fetch_profile") {
                    if let Some(v) = p.get_mut("software_prefix") {
                        *v = root.clone();
                    }
                }
            }
        }
    }
    for (key, value) in &bt.set {
        let path: Vec<String> = key.split('.').map(str::to_string).collect();
        if path.iter().any(String::is_empty) || path[0] == "build_types" || key == ENV_OVERRIDES_KEY
        {
            return Err(bad(&format_args!(
                "set: `{key}` is not a key a build type sets"
            )));
        }
        crate::run::log(
            "INFO",
            "site",
            "-",
            &format!("{key} set by build type {name}"),
        );
        set_at(
            table,
            &path,
            &format!("build_types.{name}.set.\"{key}\""),
            override_value(&value.to_string()),
        )?;
    }
    Ok(bt.refuse_text)
}

/// Every string value outside `build_types` that is `old`, whole or as one
/// part of a colon-separated list, names `new` in its place.
fn rebase(table: &mut BTreeMap<String, Node>, old: &str, new: &str) {
    fn walk(n: &mut Node, old: &str, new: &str) {
        match n {
            Node::String(s) => {
                // A part that is the tree, or a path inside it.
                let moved = |p: &str| -> Option<String> {
                    let rest = p.strip_prefix(old)?;
                    (rest.is_empty() || rest.starts_with('/')).then(|| format!("{new}{rest}"))
                };
                if s.split(':').any(|p| moved(p).is_some()) {
                    *s = s
                        .split(':')
                        .map(|p| moved(p).unwrap_or_else(|| p.to_string()))
                        .collect::<Vec<_>>()
                        .join(":");
                }
            }
            Node::Array(a) => a.iter_mut().for_each(|x| walk(x, old, new)),
            Node::Table(t) => t.values_mut().for_each(|x| walk(x, old, new)),
            _ => {}
        }
    }
    for (k, v) in table.iter_mut() {
        if k != "build_types" {
            walk(v, old, new);
        }
    }
}

/// The dotted key of the first string value outside `build_types` that
/// holds `text`.
fn find_text(table: &BTreeMap<String, Node>, text: &str) -> Option<String> {
    fn walk(key: &str, n: &Node, text: &str) -> Option<String> {
        match n {
            Node::String(s) => s.contains(text).then(|| key.to_string()),
            Node::Array(a) => a
                .iter()
                .enumerate()
                .find_map(|(i, x)| walk(&format!("{key}[{i}]"), x, text)),
            Node::Table(t) => t
                .iter()
                .find_map(|(k, x)| walk(&format!("{key}.{k}"), x, text)),
            _ => None,
        }
    }
    table
        .iter()
        .filter(|(k, _)| k.as_str() != "build_types")
        .find_map(|(k, v)| walk(k, v, text))
}

/// Apply the `EB_PIPELINE__*` pairs to the table.
fn apply_overrides(
    table: &mut BTreeMap<String, Node>,
    vars: &[(String, String)],
) -> Result<(), Fail> {
    let mut sorted: Vec<&(String, String)> = vars.iter().collect();
    sorted.sort();
    // Decided by the file as written, before any variable changes it.
    let allowed = AllowedOverrides::of(table)?;
    for (name, _) in &sorted {
        allowed.check(name)?;
    }
    for (name, raw) in sorted {
        apply_override(table, name, raw)?;
    }
    Ok(())
}

/// The key no variable sets: it decides which variables count.
const ENV_OVERRIDES_KEY: &str = "site.env_overrides";

/// `site.env_overrides` as the site file writes it.
enum AllowedOverrides {
    All,
    None,
    Keys(Vec<String>),
}

impl AllowedOverrides {
    /// Read the key from the file's own table. A value that is neither
    /// `all`, `none` nor an array of strings is an error here, so that a
    /// mistyped key never means `all`.
    fn of(table: &BTreeMap<String, Node>) -> Result<Self, Fail> {
        let value = match table.get("site") {
            Some(Node::Table(site)) => site.get("env_overrides"),
            _ => None,
        };
        let bad = || {
            Fail::usage(format!(
                "{ENV_OVERRIDES_KEY}: expected \"all\", \"none\" or an array of dotted keys"
            ))
        };
        match value {
            None => Ok(Self::All),
            Some(Node::String(mode)) => match mode.as_str() {
                "all" => Ok(Self::All),
                "none" => Ok(Self::None),
                _ => Err(bad()),
            },
            Some(Node::Array(keys)) => keys
                .iter()
                .map(|k| match k {
                    Node::String(key) => Ok(key.clone()),
                    _ => Err(bad()),
                })
                .collect::<Result<Vec<_>, _>>()
                .map(Self::Keys),
            Some(_) => Err(bad()),
        }
    }

    /// Refuse the variable `name` unless the file allows the key it sets.
    fn check(&self, name: &str) -> Result<(), Fail> {
        let key = override_path(name)?.join(".");
        if key == ENV_OVERRIDES_KEY {
            return Err(Fail::usage(format!(
                "{name}: {ENV_OVERRIDES_KEY} is set in the site file only"
            )));
        }
        match self {
            Self::All => Ok(()),
            Self::None => Err(Fail::usage(format!(
                "{name}: {ENV_OVERRIDES_KEY} = \"none\" in the site file allows no {OVERRIDE_PREFIX}* variable; unset it"
            ))),
            Self::Keys(keys) if keys.iter().any(|k| k == &key) => Ok(()),
            Self::Keys(_) => Err(Fail::usage(format!(
                "{name}: {ENV_OVERRIDES_KEY} in the site file does not list `{key}`; unset the variable or list the key"
            ))),
        }
    }
}

fn override_path(name: &str) -> Result<Vec<String>, Fail> {
    let rest = name.strip_prefix(OVERRIDE_PREFIX).unwrap_or(name);
    let parts: Vec<String> = rest.split("__").map(str::to_ascii_lowercase).collect();
    let ok = parts.iter().all(|p| {
        !p.is_empty()
            && p.chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
    });
    if !ok {
        return Err(Fail::usage(format!(
            "{name}: an override names SECTION__KEY in letters, digits and single underscores"
        )));
    }
    Ok(parts)
}

fn override_value(raw: &str) -> Node {
    toml::from_str::<BTreeMap<String, Node>>(&format!("v = {raw}"))
        .ok()
        .and_then(|mut t| t.remove("v"))
        .unwrap_or_else(|| Node::String(raw.to_string()))
}

fn apply_override(table: &mut BTreeMap<String, Node>, name: &str, raw: &str) -> Result<(), Fail> {
    let path = override_path(name)?;
    crate::run::log(
        "INFO",
        "site",
        "-",
        &format!("{} set from {name}", path.join(".")),
    );
    set_at(table, &path, name, override_value(raw))
}

/// Set the value at `path`, creating missing tables. `name` labels an error.
fn set_at(
    table: &mut BTreeMap<String, Node>,
    path: &[String],
    name: &str,
    value: Node,
) -> Result<(), Fail> {
    let (last, parents) = path.split_last().expect("a path has one part");
    let mut here = table;
    for (i, part) in parents.iter().enumerate() {
        let entry = here
            .entry(part.clone())
            .or_insert_with(|| Node::Table(BTreeMap::new()));
        here = match entry {
            Node::Table(t) => t,
            _ => {
                return Err(Fail::usage(format!(
                    "{name}: `{}` is not a table; an override cannot reach inside it",
                    path[..=i].join(".")
                )))
            }
        };
    }
    match here.get(last) {
        Some(Node::Array(a)) if a.iter().any(|x| matches!(x, Node::Table(_))) => {
            return Err(Fail::usage(format!(
                "{name}: `{}` is an array of tables; set it in the site file",
                path.join(".")
            )))
        }
        Some(Node::Table(_)) => {
            return Err(Fail::usage(format!(
                "{name}: `{}` is a table; name one of its keys",
                path.join(".")
            )))
        }
        _ => {}
    }
    here.insert(last.clone(), value);
    Ok(())
}

/// One TOML value, with whole numbers kept up to `u64::MAX`.
///
/// The `toml` crate's `Value` type rejects an integer past `i64::MAX`.
#[derive(Clone, Serialize)]
#[serde(untagged)]
enum Node {
    String(String),
    Integer(i64),
    Whole(u64),
    Float(f64),
    Boolean(bool),
    Datetime(toml::value::Datetime),
    Array(Vec<Node>),
    Table(BTreeMap<String, Node>),
}

/// Field name `toml` uses when it presents a datetime as a map.
const TOML_DATETIME_FIELD: &str = "$__toml_private_datetime";

impl<'de> Deserialize<'de> for Node {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        deserializer.deserialize_any(NodeVisitor)
    }
}

struct NodeVisitor;

impl<'de> Visitor<'de> for NodeVisitor {
    type Value = Node;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a TOML value")
    }

    fn visit_bool<E>(self, value: bool) -> Result<Node, E> {
        Ok(Node::Boolean(value))
    }

    fn visit_i64<E>(self, value: i64) -> Result<Node, E> {
        Ok(Node::Integer(value))
    }

    fn visit_u64<E>(self, value: u64) -> Result<Node, E> {
        Ok(Node::Whole(value))
    }

    fn visit_f64<E>(self, value: f64) -> Result<Node, E> {
        Ok(Node::Float(value))
    }

    fn visit_str<E>(self, value: &str) -> Result<Node, E> {
        Ok(Node::String(value.to_string()))
    }

    fn visit_string<E>(self, value: String) -> Result<Node, E> {
        Ok(Node::String(value))
    }

    fn visit_seq<A>(self, mut seq: A) -> Result<Node, A::Error>
    where
        A: SeqAccess<'de>,
    {
        let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
        while let Some(item) = seq.next_element()? {
            out.push(item);
        }
        Ok(Node::Array(out))
    }

    fn visit_map<A>(self, mut map: A) -> Result<Node, A::Error>
    where
        A: MapAccess<'de>,
    {
        let Some(key) = map.next_key::<String>()? else {
            return Ok(Node::Table(BTreeMap::new()));
        };
        if key == TOML_DATETIME_FIELD {
            let text: String = map.next_value()?;
            let datetime = text.parse().map_err(de::Error::custom)?;
            return Ok(Node::Datetime(datetime));
        }
        let mut table = BTreeMap::new();
        table.insert(key, map.next_value()?);
        while let Some(key) = map.next_key::<String>()? {
            if table.insert(key.clone(), map.next_value()?).is_some() {
                return Err(de::Error::custom(format!("duplicate key: `{key}`")));
            }
        }
        Ok(Node::Table(table))
    }
}

const PLACEHOLDERS: &[&str] = &["project", "build", "phase", "target"];

/// Placeholders of a site path that takes one value per target.
const PER_TARGET: &[&str] = &["target"];

/// Placeholders of `filesystems.build_path`.
const BUILD_PATH: &[&str] = &["target", "job_dir"];

/// Placeholders of `filesystems.job_dir`, which only the job knows.
const PER_JOB: &[&str] = &["job", "user"];

fn name_ok(s: &str) -> bool {
    !s.is_empty()
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

fn env_name_ok(s: &str) -> bool {
    !s.is_empty()
        && !s.starts_with(|c: char| c.is_ascii_digit())
        && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn validate_env_map(path: &str, values: &BTreeMap<String, String>, errs: &mut Vec<String>) {
    for name in values.keys().filter(|name| !env_name_ok(name)) {
        errs.push(format!(
            "{path}: `{name}` is not an environment variable name"
        ));
    }
}

/// Check one `[[modules.env]]` entry. Each value goes into a modulefile as a
/// Lua string, so a value that would need escaping is refused rather than
/// escaped: the line in the module reads exactly as the site file wrote it.
fn validate_module_env(path: &str, m: &crate::schema::ModuleEnv, errs: &mut Vec<String>) {
    let glob_char =
        |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '+' | '*' | '?');
    match m.module.split_once('/') {
        Some((name, version))
            if !name.is_empty()
                && !version.is_empty()
                && !version.contains('/')
                && name.chars().all(glob_char)
                && version.chars().all(glob_char) => {}
        _ => errs.push(format!(
            "{path}.module: `{}` is not a `Name/version` glob of letters, digits, `._-+`, `*` and `?`, such as `OpenMPI/*`",
            m.module
        )),
    }
    if let Some(k) = &m.provider {
        if !name_ok(k) {
            errs.push(format!("{path}.provider: `{k}` is not a provider key"));
        }
    }
    if m.reason.trim().is_empty() || m.reason.chars().any(char::is_control) {
        errs.push(format!(
            "{path}.reason: give one line saying why the site adds the settings, such as a ticket"
        ));
    }
    if m.set.is_empty() {
        errs.push(format!("{path}.set: names no variable"));
    }
    validate_env_map(&format!("{path}.set"), &m.set, errs);
    for (k, v) in &m.set {
        if v.chars().any(|c| c.is_control() || c == '"' || c == '\\') {
            errs.push(format!(
                "{path}.set.{k}: the value has a quote, a backslash or a control character, which the modulefile line cannot carry as written"
            ));
        }
    }
}

/// Report unknown or unbalanced `{placeholder}` uses in `text`.
fn check_placeholders(key: &str, text: &str, allowed: &[&str], errs: &mut Vec<String>) {
    let mut rest = text;
    while let Some(i) = rest.find('{') {
        match rest[i..].find('}') {
            Some(j) => {
                let name = &rest[i + 1..i + j];
                if !allowed.contains(&name) {
                    let known: Vec<String> = allowed.iter().map(|a| format!("{{{a}}}")).collect();
                    errs.push(format!(
                        "{key}: unknown placeholder {{{name}}}; known: {}",
                        known.join(", ")
                    ));
                }
                rest = &rest[i + j + 1..];
            }
            None => {
                errs.push(format!("{key}: unbalanced `{{`"));
                break;
            }
        }
    }
}

const ROUTE_ALL: &[&str] = &[
    "phase_dir",
    "log_dir",
    "work_dir",
    "target",
    "phase",
    "runtime_root",
    "shares_ro",
    "shares_rw",
];
const ROUTE_BASIC: &[&str] = &["phase_dir", "log_dir", "work_dir", "target", "phase"];

/// `[attest]` paths, the signing key and the verifier lines.
fn validate_attest(site: &Site, e: &mut Vec<String>) {
    if site.attest_on().is_none() {
        return;
    }
    let a = site.attest.as_ref().expect("attest enabled");
    match a.log_dir.as_deref() {
        Some(p) if p.starts_with('/') => {}
        Some(p) => e.push(format!("attest.log_dir: `{p}` is not an absolute path")),
        None => e.push("attest.log_dir: required when [attest] is enabled".into()),
    }
    match a.key.as_deref() {
        Some(p) if p.starts_with('/') => {}
        Some(p) => e.push(format!("attest.key: `{p}` is not an absolute path")),
        None => e.push("attest.key: required when [attest] is enabled".into()),
    }
    match a.origin.as_deref() {
        Some(o) if !o.is_empty() && !o.chars().any(char::is_whitespace) => {}
        _ => e.push("attest.origin: required when [attest] is enabled, with no whitespace".into()),
    }
    if a.trusted.is_empty() {
        e.push(
            "attest.trusted: at least one verifier line is required when [attest] is enabled"
                .into(),
        );
    }
    for line in &a.trusted {
        if line.is_empty() || line.split('+').count() < 3 {
            e.push(format!("attest.trusted: `{line}` is not name+keyid+base64"));
        }
    }
    if a.bin.is_empty() {
        e.push("attest.bin: must not be empty".into());
    }
    if let Some(n) = &a.image_digest_env {
        if !env_name_ok(n) {
            e.push(format!(
                "attest.image_digest_env: `{n}` is not an environment variable name"
            ));
        }
    }
    let trees = crate::attest::easyconfig_trees(site);
    if trees.is_empty() {
        e.push(
            "[attest] enabled needs easyconfigs, on attest.easyconfigs, resume.easyconfigs or shards.easyconfigs"
                .into(),
        );
    }
    for p in trees.iter().chain(&a.easyblocks).chain(&a.patches) {
        if !p.starts_with('/') {
            e.push(format!("attest path: `{p}` is not an absolute path"));
        }
    }
}

/// `[resume]` trees, and the repository that names a requeued workspace.
fn validate_resume(site: &Site, e: &mut Vec<String>) {
    if site.resume_on().is_none() {
        return;
    }
    let trees = crate::resume::easyconfig_trees(site);
    if trees.is_empty() {
        e.push(
            "[resume] enabled needs easyconfigs, on resume.easyconfigs or shards.easyconfigs"
                .into(),
        );
    }
    for p in &trees {
        if !p.starts_with('/') {
            e.push(format!("resume easyconfigs: `{p}` is not an absolute path"));
        }
    }
    if site.filesystems.job_dir.is_none() {
        return;
    }
    match &site.filesystems.configs_repo {
        Some(p) if p.starts_with('/') => {}
        Some(p) => e.push(format!(
            "filesystems.configs_repo: `{p}` is not an absolute path, which [resume] needs to name the requeued workspace"
        )),
        None => e.push(
            "filesystems.configs_repo: required when [resume] is enabled and filesystems.job_dir is set"
                .into(),
        ),
    }
}

/// `filesystems.job_dir` and the paths that name it.
fn validate_job_dir(site: &Site, e: &mut Vec<String>) {
    let fs = &site.filesystems;
    let paths = [("build_path", &fs.build_path), ("tmp", &fs.tmp)];
    let Some(j) = &fs.job_dir else {
        for (k, v) in paths {
            if v.contains("{job_dir}") {
                e.push(format!(
                    "filesystems.{k}: {{job_dir}} needs filesystems.job_dir"
                ));
            }
        }
        return;
    };
    check_placeholders("filesystems.job_dir", j, PER_JOB, e);
    if !j.starts_with('/') {
        e.push(format!(
            "filesystems.job_dir: `{j}` is not an absolute path"
        ));
    }
    if !j.contains("{job}") {
        e.push(
            "filesystems.job_dir: must hold {job}, which makes the directory the job's own".into(),
        );
    }
    if site.scheduler.kind != "slurm" {
        e.push(format!(
            "filesystems.job_dir: needs scheduler.kind = \"slurm\", found `{}`; the Slurm job id names the directory",
            site.scheduler.kind
        ));
    }
    if !paths.iter().any(|(_, v)| v.contains("{job_dir}")) {
        e.push(
            "filesystems.job_dir: neither filesystems.build_path nor filesystems.tmp has {job_dir}"
                .into(),
        );
    }
    if !fs.build_path.contains("{job_dir}") {
        return;
    }
    for t in &site.targets {
        let Some(r) = &t.route else { continue };
        if route_names_unresolved_job_dir(&t.name, &fs.build_path, r) {
            e.push(format!(
                "targets.{}.route: {{work_dir}} is filesystems.build_path, whose {{job_dir}} is resolved inside the job, after the route has started",
                t.name
            ));
        }
    }
}

/// Whether `route`, which starts before the job, still names a directory the
/// job has not resolved. Placeholders are filled as a run fills them, so
/// `{work_dir}` named directly, arriving through `{runtime_root}`, or left
/// in the route command is seen too.
fn route_names_unresolved_job_dir(target: &str, build_path: &str, route: &Route) -> bool {
    let work = build_path.replace("{target}", target);
    let root = route.runtime_root.as_deref().unwrap_or("");
    let basic = |s: &str| s.replace("{work_dir}", &work).replace("{target}", target);
    let shares_ro = route
        .shares_ro
        .iter()
        .map(|s| basic(s))
        .collect::<Vec<_>>()
        .join(":");
    let shares_rw = route
        .shares_rw
        .iter()
        .map(|s| basic(s))
        .collect::<Vec<_>>()
        .join(":");
    let full = |s: &str| {
        basic(s)
            .replace("{runtime_root}", root)
            .replace("{shares_ro}", &shares_ro)
            .replace("{shares_rw}", &shares_rw)
    };
    let unresolved = |s: &str| {
        s.contains("{job_dir}")
            || s.contains("{work_dir}")
            || s.contains("{job}")
            || s.contains("{user}")
    };
    unresolved(root)
        || route.command.as_deref().is_some_and(unresolved)
        || route.args.iter().any(|a| unresolved(&full(a)))
        || route.env.values().any(|v| unresolved(&full(v)))
        || route
            .shares_ro
            .iter()
            .chain(&route.shares_rw)
            .any(|s| unresolved(&basic(s)))
}

fn validate_route(t: &str, r: &Route, e: &mut Vec<String>) {
    let extra = !r.args.is_empty()
        || !r.env.is_empty()
        || r.runtime_root.is_some()
        || !r.shares_ro.is_empty()
        || !r.shares_rw.is_empty()
        || r.receipt_digest_env.is_some()
        || r.phases != ["build"];
    if r.kind == "none" && extra {
        e.push(format!(
            "targets.{t}.route: args, env, runtime_root, shares, receipt_digest_env and phases need kind command"
        ));
    }
    for p in &r.phases {
        if !matches!(p.as_str(), "build" | "sources") {
            e.push(format!(
                "targets.{t}.route.phases: expected build or sources, found `{p}`"
            ));
        }
    }
    if r.phases.is_empty() {
        e.push(format!("targets.{t}.route.phases: must not be empty"));
    }
    for a in &r.args {
        check_placeholders(&format!("targets.{t}.route.args"), a, ROUTE_ALL, e);
    }
    for (k, v) in &r.env {
        check_placeholders(&format!("targets.{t}.route.env.{k}"), v, ROUTE_ALL, e);
    }
    validate_env_map(&format!("targets.{t}.route.env"), &r.env, e);
    for s in r.shares_ro.iter().chain(&r.shares_rw) {
        check_placeholders(&format!("targets.{t}.route.shares"), s, ROUTE_BASIC, e);
    }
    if let Some(n) = &r.receipt_digest_env {
        if !env_name_ok(n) {
            e.push(format!(
                "targets.{t}.route.receipt_digest_env: use letters, digits and `_`"
            ));
        }
    }
}

fn validate_select(t: &str, s: &Select, e: &mut Vec<String>) {
    if !s.option.starts_with("--") || s.option.len() < 3 || s.option.contains(['=', ' ']) {
        let bare = s.option.trim_start_matches('-');
        let hint = if bare.is_empty() || bare.contains(['=', ' ']) {
            String::new()
        } else {
            format!("; write `--{bare}`")
        };
        e.push(format!(
            "targets.{t}.select.option: expected a long option with its leading dashes, such as `--name`, found `{}`{hint}",
            s.option
        ));
    }
    if s.value.trim().is_empty() {
        e.push(format!("targets.{t}.select.value: must not be empty"));
    }
    if s.separator.is_empty() {
        e.push(format!("targets.{t}.select.separator: must not be empty"));
    } else if s.value.contains(&s.separator) {
        e.push(format!(
            "targets.{t}.select.value: contains the separator `{}`",
            s.separator
        ));
    }
    if !matches!(s.when_absent.as_str(), "all" | "none") {
        e.push(format!(
            "targets.{t}.select.when_absent: expected all or none, found `{}`",
            s.when_absent
        ));
    }
    for alias in &s.aliases {
        if alias.trim().is_empty() {
            e.push(format!(
                "targets.{t}.select.aliases: an alias must not be empty"
            ));
        } else if alias.trim() != alias {
            e.push(format!(
                "targets.{t}.select.aliases: `{alias}` has surrounding whitespace, which no token of a line keeps"
            ));
        } else if !s.separator.is_empty() && alias.contains(&s.separator) {
            e.push(format!(
                "targets.{t}.select.aliases: `{alias}` contains the separator `{}`",
                s.separator
            ));
        } else if alias == &s.value {
            e.push(format!(
                "targets.{t}.select.aliases: `{alias}` repeats select.value"
            ));
        }
    }
    if let Some(x) = &s.exclude_option {
        if !x.starts_with("--") || x.len() < 3 || x.contains(['=', ' ']) {
            e.push(format!(
                "targets.{t}.select.exclude_option: expected a long option with its leading dashes, such as `--name`, found `{x}`"
            ));
        } else if x == &s.option {
            e.push(format!(
                "targets.{t}.select.exclude_option: must differ from select.option"
            ));
        }
    }
}

/// `[list]`: option names as a line writes them, and absolute trees.
fn validate_list_policy(site: &Site, e: &mut Vec<String>) {
    let Some(policy) = &site.list else {
        return;
    };
    if let Some(allowed) = &policy.allowed_options {
        for o in allowed {
            let long = o.starts_with("--") && o.len() > 2;
            let short = !o.starts_with("--") && o.starts_with('-') && o.chars().count() == 2;
            if !(long || short) || o.contains(['=', ' ', '\t']) {
                e.push(format!(
                    "list.allowed_options: `{o}` is not an option name with its leading dashes and without a value, such as `--rebuild` or `-f`"
                ));
            }
        }
        for t in &site.targets {
            let Some(s) = &t.select else {
                continue;
            };
            let kept = |name: &String| !s.strip && !allowed.contains(name);
            for name in std::iter::once(&s.option).chain(&s.exclude_option) {
                if kept(name) {
                    e.push(format!(
                        "targets.{}.select: `{name}` stays on the line without `strip`, and list.allowed_options does not list it, so every line that carries it is refused",
                        t.name
                    ));
                }
            }
        }
    }
    for o in &policy.refuse_written {
        let long = o.starts_with("--") && o.len() > 2;
        let short = !o.starts_with("--") && o.starts_with('-') && o.chars().count() == 2;
        if !(long || short) || o.contains(['=', ' ', '\t']) {
            e.push(format!(
                "list.refuse_written: `{o}` is not an option name with its leading dashes and without a value, such as `--force` or `-f`"
            ));
        }
    }
    for tree in policy.easyconfig_trees.iter().flatten() {
        let path = Path::new(tree);
        if !path.is_absolute()
            || path
                .components()
                .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            e.push(format!(
                "list.easyconfig_trees: `{tree}` is not an absolute path without `..`"
            ));
        }
    }
}

/// The forms EESSI accepts: `cpu_target` as `<arch>/<uarch>` or
/// `<arch>/<vendor>/<uarch>`, `accel_target` as EESSI-extend matches it.
fn validate_eessi_target(t: &Target, e: &mut Vec<String>) {
    if let Some(c) = &t.cpu_target {
        let parts: Vec<&str> = c.split('/').collect();
        let ok = matches!(parts[0], "x86_64" | "aarch64" | "riscv64" | "ppc64le")
            && (2..=3).contains(&parts.len())
            && parts
                .iter()
                .all(|p| !p.is_empty() && !p.contains(char::is_whitespace));
        if !ok {
            e.push(format!(
                "targets.{}.cpu_target: expected an EESSI CPU subdirectory such as `x86_64/amd/zen4` or `aarch64/neoverse_v1`, found `{c}`",
                t.name
            ));
        }
    }
    if let Some(a) = t.accel_target.as_deref().filter(|a| !a.is_empty()) {
        let nvidia = a
            .strip_prefix("accel/nvidia/cc")
            .is_some_and(|cc| !cc.is_empty() && cc.bytes().all(|b| b.is_ascii_digit()));
        let amd = a.strip_prefix("accel/amd/gfx").is_some_and(|g| {
            !g.is_empty()
                && g.bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        });
        if !(nvidia || amd) {
            e.push(format!(
                "targets.{}.accel_target: expected `accel/nvidia/cc<digits>` or `accel/amd/gfx<hex>`, found `{a}`",
                t.name
            ));
        }
    }
}

/// Semantic validation. Returns every problem found.
pub fn validate(site: &Site, lists_dir: Option<&Path>) -> Vec<String> {
    let mut e = Vec::new();
    if site.schema_version != 1 {
        e.push(format!(
            "schema_version: expected 1, found {}",
            site.schema_version
        ));
    }
    if site.kind != "site" {
        e.push(format!("kind: expected \"site\", found \"{}\"", site.kind));
    }
    if !name_ok(&site.site.name) {
        e.push("site.name: use letters, digits, `.`, `_` and `-`".into());
    }
    match &site.site.env_overrides {
        EnvOverrides::Mode(m) if matches!(m.as_str(), "all" | "none") => {}
        EnvOverrides::Mode(m) => e.push(format!(
            "{ENV_OVERRIDES_KEY}: expected \"all\", \"none\" or an array of dotted keys, found `{m}`"
        )),
        EnvOverrides::Keys(keys) => {
            for k in keys {
                let parts_ok = k.split('.').all(|p| {
                    !p.is_empty()
                        && p.chars()
                            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
                });
                if !parts_ok {
                    e.push(format!(
                        "{ENV_OVERRIDES_KEY}: `{k}` is not a dotted key in lowercase, such as `filesystems.scratch`"
                    ));
                } else if k == ENV_OVERRIDES_KEY {
                    e.push(format!(
                        "{ENV_OVERRIDES_KEY}: `{k}` is set in the site file only"
                    ));
                }
            }
        }
    }
    if let Some(p) = &site.site.project {
        if !name_ok(p) {
            e.push("site.project: use letters, digits, `.`, `_` and `-`".into());
        }
    }
    if let Some(t) = &site.site.tools {
        for (k, s) in [
            ("eb_stack", &t.eb_stack),
            ("eb_keep_logs", &t.eb_keep_logs),
            ("eb_staged_rebuild", &t.eb_staged_rebuild),
            ("eb_local", &t.eb_local),
        ] {
            if let Some(v) = s.as_ref().and_then(|s| s.min_version.as_ref()) {
                if parse_version(v).is_none() {
                    e.push(format!(
                        "site.tools.{k}.min_version: `{v}` is not dotted numbers"
                    ));
                }
            }
        }
    }
    match site.scheduler.kind.as_str() {
        "slurm" | "local" => {}
        k => e.push(format!(
            "scheduler.kind: expected slurm or local, found `{k}`"
        )),
    }
    if site.scheduler.kind == "slurm" {
        match site.scheduler.launch.split_whitespace().next() {
            None => e.push("scheduler.launch: required with kind = \"slurm\"".into()),
            Some(p) if !p.starts_with('/') => e.push(format!(
                "scheduler.launch: `{p}` is not an absolute path; no program is looked up on PATH"
            )),
            Some(_) => {}
        }
    }
    validate_env_map("scheduler.env", &site.scheduler.env, &mut e);
    check_placeholders(
        "scheduler.job_name_template",
        &site.scheduler.job_name_template,
        PLACEHOLDERS,
        &mut e,
    );

    if site.targets.is_empty() {
        e.push("targets: at least one target is required".into());
    }
    let mut seen = BTreeSet::new();
    for t in &site.targets {
        if !name_ok(&t.name) {
            e.push(format!("targets: invalid name `{}`", t.name));
        } else if matches!(t.name.as_str(), "." | "..") {
            e.push(format!(
                "targets: invalid name `{}`; a target name is a directory name, of its log directory and wherever {{target}} expands",
                t.name
            ));
        }
        if !seen.insert(t.name.clone()) {
            e.push(format!("targets: duplicate name `{}`", t.name));
        }
        if let Some(r) = &t.route {
            match r.kind.as_str() {
                "none" => {}
                "command" => {
                    if r.command.as_deref().is_none_or(|c| c.trim().is_empty()) {
                        e.push(format!(
                            "targets.{}.route: kind command needs `command`",
                            t.name
                        ));
                    }
                }
                k => e.push(format!(
                    "targets.{}.route.kind: expected none or command, found `{k}`",
                    t.name
                )),
            }
            validate_route(&t.name, r, &mut e);
        }
        if let Some(s) = &t.select {
            validate_select(&t.name, s, &mut e);
        }
        for (package, values) in &t.package_env {
            validate_env_map(
                &format!("targets.{}.package_env.{package}", t.name),
                values,
                &mut e,
            );
        }
        if site.eessi_on().is_some() {
            validate_eessi_target(t, &mut e);
        }
        if let Some(dir) = lists_dir {
            for l in &t.build_lists {
                if !dir.join(l).is_file() {
                    e.push(format!(
                        "targets.{}.build_lists: `{}` not found in {}",
                        t.name,
                        l,
                        dir.display()
                    ));
                }
            }
        }
    }

    validate_list_policy(site, &mut e);

    let fs = &site.filesystems;
    if !matches!(fs.export_install_vars.as_str(), "single" | "split") {
        e.push(format!(
            "filesystems.export_install_vars: expected single or split, found `{}`",
            fs.export_install_vars
        ));
    }
    if site.eessi_on().is_some_and(|es| es.site_install) && fs.export_install_vars == "split" {
        e.push(
            "filesystems.export_install_vars: `split` with modules.eessi.site_install; EasyBuild prefers EASYBUILD_INSTALLPATH_SOFTWARE and EASYBUILD_INSTALLPATH_MODULES to the EASYBUILD_INSTALLPATH EESSI-extend sets when it loads, so every install would land outside the EESSI tree, where the install path checks of the EESSI hooks do not apply: use `single`"
                .into(),
        );
    }
    for (k, v) in [
        ("scratch", &fs.scratch),
        ("tmp", &fs.tmp),
        ("build_path", &fs.build_path),
        ("install_root", &fs.install_root),
        ("log_root", &fs.log_root),
    ] {
        if v.trim().is_empty() {
            e.push(format!("filesystems.{k}: must not be empty"));
        }
    }
    check_placeholders("filesystems.build_path", &fs.build_path, BUILD_PATH, &mut e);
    // {target} in tmp has a message of its own below.
    check_placeholders(
        "filesystems.tmp",
        &fs.tmp.replace("{target}", ""),
        &["job_dir"],
        &mut e,
    );
    for p in &fs.source_paths {
        check_placeholders("filesystems.source_paths", p, PER_TARGET, &mut e);
    }
    let shared = [
        ("scratch", Some(&fs.scratch)),
        ("tmp", Some(&fs.tmp)),
        ("install_root", Some(&fs.install_root)),
        ("log_root", Some(&fs.log_root)),
        ("shard_dir", fs.shard_dir.as_ref()),
        ("configs_repo", fs.configs_repo.as_ref()),
    ];
    for (k, v) in shared {
        if v.is_some_and(|v| v.contains("{target}")) {
            e.push(format!(
                "filesystems.{k}: {{target}} expands in filesystems.build_path, filesystems.source_paths and rebuild.state_root only"
            ));
        }
        if k != "tmp" && v.is_some_and(|v| v.contains("{job_dir}")) {
            e.push(format!(
                "filesystems.{k}: {{job_dir}} expands in filesystems.build_path and filesystems.tmp only"
            ));
        }
    }
    validate_job_dir(site, &mut e);

    if let Some(a) = &site.admission {
        if !matches!(a.lock_kind.as_str(), "flock" | "posix") {
            e.push(format!(
                "admission.lock_kind: expected flock or posix, found `{}`",
                a.lock_kind
            ));
        }
        if a.enabled && a.default_footprint.is_none() {
            e.push("admission.default_footprint: required when admission is enabled".into());
        }
        if a.quota_cmd.is_some() {
            e.push("admission.quota_cmd: removed in 0.11.0; eb-pipeline has no shell command line run: set quota_gpfs and quota_user to read a GPFS quota, or quota_json".into());
        }
        if a.live_jobs_cmd.is_some() {
            e.push("admission.live_jobs_cmd: removed in 0.11.0; eb-pipeline has no shell command line run: set live_jobs_user, and live_jobs_skip for the job names that do not count".into());
        }
        if a.quota_gpfs.is_some() && a.quota_json.is_some() {
            e.push("admission: quota_gpfs and quota_json are two quota sources; set one".into());
        }
        if a.quota_gpfs.is_some() != a.quota_user.is_some() {
            e.push("admission.quota_user: set it with quota_gpfs, and only then".into());
        }
        if a.quota_gpfs.is_some() != a.mmlsquota.is_some() {
            e.push("admission.mmlsquota: the absolute path of mmlsquota, set with quota_gpfs, and only then".into());
        }
        if a.live_jobs_user.is_none() && !a.live_jobs_skip.is_empty() {
            e.push("admission: live_jobs_skip is only read with live_jobs_user".into());
        }
        let sch = &site.scheduler;
        if a.live_jobs_user.is_some() && sch.squeue.is_none() {
            e.push(
                "admission.live_jobs_user: needs scheduler.squeue, the absolute path of squeue"
                    .into(),
            );
        }
        if !a.anchor.is_empty() {
            for (key, v) in [
                ("sbatch", &sch.sbatch),
                ("squeue", &sch.squeue),
                ("scancel", &sch.scancel),
            ] {
                if v.is_none() {
                    e.push(format!(
                        "admission.anchor: needs scheduler.{key}, the absolute path of {key}"
                    ));
                }
            }
        }
        for (key, v) in [
            ("quota_gpfs", &a.quota_gpfs),
            ("quota_user", &a.quota_user),
            ("live_jobs_user", &a.live_jobs_user),
        ] {
            if v.as_deref()
                .is_some_and(|v| v.is_empty() || v.starts_with('-'))
            {
                e.push(format!("admission.{key}: empty, or read as an option"));
            }
        }
        for p in &a.live_jobs_skip {
            if p.is_empty() {
                e.push("admission.live_jobs_skip: an empty prefix leaves out every job".into());
            }
        }
        for w in &a.anchor {
            if w.trim().is_empty()
                || w.starts_with("--wrap")
                || w.starts_with("--job-name")
                || w.starts_with("--output")
            {
                e.push(format!(
                    "admission.anchor: `{w}` is not an sbatch argument the anchor takes; run sets the script, the job name and the output"
                ));
            }
        }
        if !env_name_ok(&a.job_id_env) {
            e.push("admission.job_id_env: use letters, digits and `_`".into());
        }
        if a.attempts == 0 {
            e.push("admission.attempts: must be at least 1".into());
        }
    }
    if let Some(s) = &site.shards {
        let mut seen_dirs = BTreeSet::new();
        for path in &s.installed_modules_dirs {
            if !seen_dirs.insert(path) {
                e.push(format!(
                    "shards.installed_modules_dirs: duplicate path `{path}`"
                ));
            }
        }
        let mut seen_env = BTreeSet::new();
        for n in &s.installed_modules_dirs_from_env {
            if !env_name_ok(n) {
                e.push(format!(
                    "shards.installed_modules_dirs_from_env: `{n}` is not a variable name"
                ));
            }
            if !seen_env.insert(n) {
                e.push(format!(
                    "shards.installed_modules_dirs_from_env: duplicate variable `{n}`"
                ));
            }
        }
        for (key, names) in [
            ("easyconfigs_from_env", &s.easyconfigs_from_env),
            ("build_robot_paths_from_env", &s.build_robot_paths_from_env),
        ] {
            let mut seen = BTreeSet::new();
            for n in names {
                if !env_name_ok(n) {
                    e.push(format!("shards.{key}: `{n}` is not a variable name"));
                }
                if !seen.insert(n) {
                    e.push(format!("shards.{key}: duplicate variable `{n}`"));
                }
            }
        }
        if let Some(repo) = &s.easyconfigs_repo {
            if !repo.starts_with('/') {
                e.push(format!(
                    "shards.easyconfigs_repo: `{repo}` is not an absolute path"
                ));
            }
            if s.build_robot_paths_from_env.is_empty() && !s.planning_robot_paths {
                e.push("shards.easyconfigs_repo: needs build_robot_paths_from_env or planning_robot_paths, which --materialize requires".into());
            }
        } else if !s.build_robot_paths_from_env.is_empty() {
            e.push(
                "shards.build_robot_paths_from_env: has no effect without easyconfigs_repo".into(),
            );
        }
        if s.git.as_deref().is_some_and(|g| !g.starts_with('/')) {
            e.push("shards.git: not an absolute path; no program is looked up on PATH".into());
        }
        match (&s.easyconfigs_url, &s.easyconfigs_repo) {
            (Some(_), None) => e.push("shards.easyconfigs_url: needs easyconfigs_repo".into()),
            (Some(_), Some(_)) if s.git.is_none() => {
                e.push("shards.easyconfigs_url: needs shards.git, the absolute path of git".into())
            }
            (None, _) if !s.easyconfigs_fallback_urls.is_empty() => e.push(
                "shards.easyconfigs_fallback_urls: has no effect without easyconfigs_url".into(),
            ),
            _ => {}
        }
        for (key, u) in s
            .easyconfigs_url
            .iter()
            .map(|u| ("easyconfigs_url", u))
            .chain(
                s.easyconfigs_fallback_urls
                    .iter()
                    .map(|u| ("easyconfigs_fallback_urls", u)),
            )
        {
            if u.trim().is_empty() || u.starts_with('-') {
                e.push(format!("shards.{key}: `{u}` is not a repository URL"));
            }
        }
        if s.easyconfigs_branch.trim().is_empty() || s.easyconfigs_branch.starts_with('-') {
            e.push(format!(
                "shards.easyconfigs_branch: `{}` is not a branch name",
                s.easyconfigs_branch
            ));
        }
        for (i, d) in s.planning_module_dirs.iter().enumerate() {
            let ok = crate::exec::expand_vars(d, &|n| env_name_ok(n).then(|| "/x".to_string()))
                .is_some_and(|x| x.starts_with('/'));
            if !ok {
                e.push(format!(
                    "shards.planning_module_dirs[{i}]: `{d}` is not an absolute path whose `${{NAME}}` are variable names"
                ));
            }
        }
        for (i, g) in s.planning_modulepath_match.iter().enumerate() {
            if g.trim().is_empty() {
                e.push(format!(
                    "shards.planning_modulepath_match[{i}]: must not be empty"
                ));
            }
        }
        if s.enabled
            && s.count >= 2
            && s.easyconfigs.is_empty()
            && s.easyconfigs_from_env.is_empty()
            && !s.planning_robot_paths
        {
            e.push("shards.easyconfigs: at least one tree is required when count >= 2".into());
        }
        if s.prelude_concurrency < 1 {
            e.push("shards.prelude_concurrency: must be at least 1".into());
        }
    }
    validate_resume(site, &mut e);
    validate_attest(site, &mut e);
    if let Some(s) = &site.sources {
        for (i, asset) in s.assets.iter().enumerate() {
            if asset.path.trim().is_empty() {
                e.push(format!("sources.assets[{i}].path: must not be empty"));
            }
            if asset.url.trim().is_empty() {
                e.push(format!("sources.assets[{i}].url: must not be empty"));
            }
            if asset.consumer.trim().is_empty() {
                e.push(format!("sources.assets[{i}].consumer: must not be empty"));
            }
            if asset.sha256.len() != 64
                || !asset
                    .sha256
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            {
                e.push(format!(
                    "sources.assets[{i}].sha256: expected 64 lowercase hexadecimal digits"
                ));
            }
            if let Some(name) = &asset.local_name {
                let p = Path::new(name);
                if name.is_empty()
                    || name.contains('\\')
                    || p.components().count() != 1
                    || !matches!(p.components().next(), Some(std::path::Component::Normal(_)))
                {
                    e.push(format!(
                        "sources.assets[{i}].local_name: expected one file name"
                    ));
                }
            }
        }
        for (i, foreign) in s.foreign.iter().enumerate() {
            for (key, value) in [
                ("source", &foreign.source),
                ("format", &foreign.format),
                ("toolchain", &foreign.toolchain),
            ] {
                if value.trim().is_empty() {
                    e.push(format!("sources.foreign[{i}].{key}: must not be empty"));
                }
            }
        }
        if s.offline_wrapper.iter().any(|part| part.is_empty()) {
            e.push("sources.offline_wrapper: entries must not be empty".into());
        }
    }
    for m in site
        .modules
        .init
        .iter()
        .filter(|m| m.contains(char::is_whitespace))
    {
        e.push(format!(
            "modules.init: `{m}` has white space; an entry is one module name, so give each module its own entry"
        ));
    }
    for (package, values) in &site.modules.package_env {
        validate_env_map(&format!("modules.package_env.{package}"), values, &mut e);
    }
    for (i, m) in site.modules.env.iter().enumerate() {
        validate_module_env(&format!("modules.env[{i}]"), m, &mut e);
    }
    if let Some(layer) = site.eessi_on() {
        for (key, name) in [
            ("cpu_override_var", &layer.cpu_override_var),
            ("accel_override_var", &layer.accel_override_var),
        ] {
            if !env_name_ok(name) {
                e.push(format!(
                    "modules.eessi.{key}: `{name}` is not an environment variable name"
                ));
            }
        }
    }
    if site.modules.shell.is_some() {
        e.push("modules.shell: removed in 0.11.0; eb-pipeline runs no shell around a step, and loads modules through Lmod's JSON interface: drop the key, and set modules.lmod_cmd if a job has no LMOD_CMD".into());
    }
    if site.modules.shell_init.is_some() {
        e.push("modules.shell_init: removed in 0.11.0; nothing sources a file before a step: set modules.lmod_cmd if a job has no LMOD_CMD, and build_wrappers for a command that wraps one line's build".into());
    }
    if site.modules.lmod_cmd.as_deref().is_some_and(str::is_empty) {
        e.push(
            "modules.lmod_cmd: empty; name the Lmod command, or drop the key to use LMOD_CMD"
                .into(),
        );
    }
    for (key, v) in [
        ("scheduler.sbatch", &site.scheduler.sbatch),
        ("scheduler.squeue", &site.scheduler.squeue),
        ("scheduler.scancel", &site.scheduler.scancel),
        (
            "admission.mmlsquota",
            &site.admission.as_ref().and_then(|a| a.mmlsquota.clone()),
        ),
    ] {
        if v.as_deref().is_some_and(|p| !p.starts_with('/')) {
            e.push(format!(
                "{key}: not an absolute path; no program is looked up on PATH"
            ));
        }
    }
    if let Some(inst) = &site.install {
        let hex = |s: &str| {
            s.len() == 64
                && s.bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        };
        let word = |s: &str| {
            !s.is_empty()
                && s != "."
                && s != ".."
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(&b))
        };
        if !inst.root.starts_with('/') {
            e.push("install.root: not an absolute path".into());
        }
        if inst
            .asset_dir
            .as_deref()
            .is_some_and(|d| !d.starts_with('/'))
        {
            e.push("install.asset_dir: not an absolute path".into());
        }
        if inst.proxy.as_deref().is_some_and(|p| {
            !(p.starts_with("http://") || p.starts_with("https://") || p.starts_with("socks5://"))
        }) {
            e.push("install.proxy: not an http://, https:// or socks5:// URL".into());
        }
        if inst.timeout_seconds == 0 {
            e.push("install.timeout_seconds: at least 1".into());
        }
        let mut seen = BTreeSet::new();
        for t in &inst.tools {
            let at = format!("install.tools.{}", t.name);
            if !word(&t.name) || !word(&t.version) {
                e.push(format!(
                    "{at}: name and version are words of letters, digits, `.`, `_`, `+` and `-`"
                ));
            }
            if !seen.insert(t.name.as_str()) {
                e.push(format!("{at}: listed twice"));
            }
            if !t.url.starts_with("https://") {
                e.push(format!("{at}.url: not an https:// URL"));
            }
            if !hex(&t.sha256) {
                e.push(format!("{at}.sha256: not 64 lowercase hex digits"));
            }
            match (&t.member, &t.program_sha256) {
                (Some(m), Some(p)) => {
                    if m.starts_with('/')
                        || m.split('/').any(|c| c.is_empty() || c == "." || c == "..")
                    {
                        e.push(format!(
                            "{at}.member: a relative path inside the archive, with no `.` or `..`"
                        ));
                    }
                    if !hex(p) {
                        e.push(format!("{at}.program_sha256: not 64 lowercase hex digits"));
                    }
                }
                (None, None) => {}
                _ => e.push(format!("{at}: member and program_sha256 go together")),
            }
        }
    }
    for (name, bt) in &site.build_types {
        if !name_ok(name) {
            e.push(format!(
                "build_types.{name}: use letters, digits, `.`, `_` and `-`"
            ));
        }
        if bt
            .install_root
            .as_deref()
            .is_some_and(|r| !r.starts_with('/'))
        {
            e.push(format!(
                "build_types.{name}.install_root: not an absolute path"
            ));
        }
        for p in &bt.refuse_options {
            if !p.starts_with("--") {
                e.push(format!(
                    "build_types.{name}.refuse_options: `{p}` is not a pattern of a long option, `--name*`"
                ));
            }
        }
        for p in bt.refuse_easyconfigs.iter().chain(&bt.refuse_text) {
            if p.is_empty() {
                e.push(format!(
                    "build_types.{name}: an empty pattern refuses everything"
                ));
            }
        }
    }
    for (name, argv) in &site.build_wrappers {
        if name.contains('/') || !name.ends_with(".eb") {
            e.push(format!(
                "build_wrappers: `{name}` is not an easyconfig file name, such as `X-1.0.eb`"
            ));
        }
        if argv.first().is_none_or(|a| a.is_empty()) {
            e.push(format!("build_wrappers.\"{name}\": names no command"));
        }
    }
    // eb-staged-rebuild copies the one `target` of a ledger configuration into
    // every record it writes.
    if let Some(r) = site.rebuild_on() {
        let mut first: BTreeMap<&str, &str> = BTreeMap::new();
        for t in site.targets.iter().filter(|t| t.staged.unwrap_or(r.staged)) {
            let Some(c) = t.ledger_config.as_deref().or(r.ledger_config.as_deref()) else {
                continue;
            };
            match first.get(c) {
                Some(other) => e.push(format!(
                    "targets.{}: records staged rebuilds through {c} as targets.{other} does, under the one target that file names; set ledger_config in each target",
                    t.name
                )),
                None => {
                    first.insert(c, &t.name);
                }
            }
        }
    }
    // eb-staged-rebuild locks a live tree through its state root, so one tree
    // takes one state root.
    if let Some(r) = site.rebuild_on().filter(|r| {
        r.state_root
            .as_deref()
            .is_some_and(|s| s.contains("{target}"))
    }) {
        let mut trees: BTreeMap<String, &str> = BTreeMap::new();
        for t in site.targets.iter().filter(|t| t.staged.unwrap_or(r.staged)) {
            let scope = Scope {
                site,
                site_file: None,
                target: t,
                build_type: None,
                run_id: String::new(),
                log_stamp: String::new(),
            };
            let tree = scope.software_root().trim_end_matches('/').to_string();
            match trees.get(&tree) {
                Some(other) => e.push(format!(
                    "targets.{}: takes staged rebuilds of the live tree {tree} as targets.{other} does, and rebuild.state_root has {{target}}, which gives that tree two state roots and two locks; drop {{target}} from state_root or give each target its own software_root",
                    t.name
                )),
                None => {
                    trees.insert(tree, &t.name);
                }
            }
        }
    }
    if let Some(r) = &site.rebuild {
        if let Some(s) = &r.state_root {
            check_placeholders("rebuild.state_root", s, PER_TARGET, &mut e);
        }
        if !matches!(
            r.backend.as_str(),
            "auto" | "bwrap" | "userns" | "installpath"
        ) {
            e.push(format!(
                "rebuild.backend: expected auto, bwrap, userns or installpath, found `{}`",
                r.backend
            ));
        }
    }
    if let Some(r) = site.logs.as_ref().and_then(|l| l.rotate.as_ref()) {
        if let Some(d) = r.delete_after_days.filter(|d| *d <= r.compress_after_days) {
            e.push(format!(
                "logs.rotate.delete_after_days: must be greater than compress_after_days ({}), found {d}",
                r.compress_after_days
            ));
        }
    }
    if let Some(c) = &site.caches {
        let sha =
            |s: &str| s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        let name = |s: &str| {
            s.bytes()
                .next()
                .is_some_and(|b| b == b'_' || b.is_ascii_alphabetic())
                && s.bytes().all(|b| b == b'_' || b.is_ascii_alphanumeric())
        };
        let finalize = !c.finalize.is_empty();
        if finalize && c.command.is_some() {
            e.push("caches: set `command` or `finalize`, not both".into());
        }
        if let Some(p) = c.finalize.first() {
            if !(p.starts_with('/') || p.starts_with("${")) {
                e.push(format!(
                    "caches.finalize: the program `{p}` is not an absolute path or a `${{NAME}}` path"
                ));
            }
        }
        match (&c.bindings, &c.bindings_sha256) {
            (_, Some(s)) if !sha(s) => {
                e.push("caches.bindings_sha256: not 64 lowercase hex digits".into())
            }
            (Some(_), None) if finalize => {
                e.push("caches.bindings_sha256: required with finalize when bindings is set".into())
            }
            _ => {}
        }
        let mut seen = BTreeSet::new();
        for ct in &c.targets {
            if !site.targets.iter().any(|t| t.name == ct.target) {
                e.push(format!("caches.targets: `{}` is not a target", ct.target));
            }
            if !seen.insert(ct.target.clone()) {
                e.push(format!("caches.targets: duplicate target `{}`", ct.target));
            }
            match &ct.config_sha256 {
                Some(s) if !sha(s) => e.push(format!(
                    "caches.targets `{}`: config_sha256 is not 64 lowercase hex digits",
                    ct.target
                )),
                None if finalize => e.push(format!(
                    "caches.targets `{}`: config_sha256 is required with finalize",
                    ct.target
                )),
                _ => {}
            }
            if finalize && ct.init_module.is_none() && c.init_module.is_none() {
                e.push(format!(
                    "caches.targets `{}`: no init_module, here or in [caches], for finalize",
                    ct.target
                ));
            }
            for k in ct.keep_env.iter().filter(|k| !name(k)) {
                e.push(format!(
                    "caches.targets `{}`: keep_env `{k}` is not a variable name",
                    ct.target
                ));
            }
        }
    }
    if let Some(s) = &site.sbom {
        if s.enabled {
            match s.lock.as_deref().filter(|p| !p.is_empty()) {
                Some(p) if Path::new(p).is_absolute() => {}
                Some(p) => e.push(format!("sbom.lock: `{p}` is not an absolute path")),
                None => e.push("sbom.lock: must name the lock file when sbom is enabled".into()),
            }
        }
    }
    if let Some(c) = &site.checks {
        if c.when != "clean" && c.when != "staged" {
            e.push(format!(
                "checks.when: expected clean or staged, found `{}`",
                c.when
            ));
        }
        if let Some(cmd) = &c.command {
            match split_args(cmd) {
                Err(err) => e.push(format!("checks.command: {}", err.msg)),
                Ok(args) if c.enabled && args.is_empty() => {
                    e.push("checks.command: must not be empty when checks are enabled".into());
                }
                Ok(_) => {}
            }
        }
    }
    if let Some(p) = &site.easyblocks_pins {
        if !p.cache.starts_with('/') {
            e.push("easyblocks_pins.cache: must be an absolute path".into());
        }
        if !p.git.starts_with('/') {
            e.push(
                "easyblocks_pins.git: not an absolute path; no program is looked up on PATH".into(),
            );
        }
        if !["https://", "ssh://", "file://"]
            .iter()
            .any(|s| p.url.starts_with(s))
        {
            e.push("easyblocks_pins.url: must start with https://, ssh:// or file://".into());
        }
        if p.cache.chars().any(|c| c.is_whitespace() || c == ',') {
            e.push("easyblocks_pins.cache: must hold no whitespace or comma, since its files go into an option value".into());
        }
        if p.timeout_seconds == 0 {
            e.push("easyblocks_pins.timeout_seconds: must be at least 1".into());
        }
    }
    for (i, b) in site.built_sources.iter().enumerate() {
        let at = format!("built_sources[{i}]");
        if !b.git.starts_with('/') {
            e.push(format!("{at}.git: `{}` is not an absolute path", b.git));
        }
        for (k, v) in [
            ("tree", &b.tree),
            ("tarball", &b.tarball),
            ("recipes", &b.recipes),
        ] {
            if v.is_empty() || v.starts_with('/') || v.split('/').any(|c| c == "..") {
                e.push(format!(
                    "{at}.{k}: `{v}` is not a path inside filesystems.configs_repo"
                ));
            }
        }
        if b.top.is_empty() || b.top.contains('/') {
            e.push(format!("{at}.top: `{}` is not one directory name", b.top));
        }
    }
    if let Some(l) = &site.licences {
        if l.enabled && l.enforce {
            if l.groups.is_empty() && l.below_version.is_empty() && l.exempt.is_empty() {
                e.push(
                    "licences: enforce is set but no group, threshold or exemption is configured"
                        .into(),
                );
            }
            let required: &[String] = l.required.as_ref().map_or(&[], |r| &r.software);
            for n in required {
                if !l.groups.contains_key(n)
                    && !l.below_version.contains_key(n)
                    && !l.exempt.contains(n)
                {
                    e.push(format!(
                        "licences.required: `{n}` has no group, threshold or exemption"
                    ));
                }
            }
        }
        for (n, v) in &l.below_version {
            if parse_version(v).is_none() {
                e.push(format!(
                    "licences.below_version.{n}: `{v}` is not dotted numbers"
                ));
            }
            if !l.groups.contains_key(n) {
                e.push(format!(
                    "licences.below_version.{n}: no group set for `{n}`"
                ));
            }
        }
        for (n, v) in &l.evidence {
            if v.is_empty() {
                e.push(format!("licences.evidence.{n}: empty"));
            }
            if !l.below_version.contains_key(n) {
                e.push(format!(
                    "licences.evidence.{n}: no below_version for `{n}`, so no version of it is exempt"
                ));
            }
        }
        for r in &l.audit_roots {
            if !r.starts_with('/') {
                e.push(format!(
                    "licences.audit_roots: `{r}` is not an absolute path"
                ));
            }
        }
        for (package, values) in &l.env {
            validate_env_map(&format!("licences.env.{package}"), values, &mut e);
        }
        if !l.gids.is_empty() {
            if l.apply.is_some() {
                e.push("licences.gids: set gids or apply, not both".into());
            }
            for (package, group) in &l.groups {
                if !l.gids.contains_key(group) {
                    e.push(format!(
                        "licences.gids: no id for group `{group}` of `{package}`"
                    ));
                }
            }
        }
        if let Some(cmd) = &l.apply {
            match split_args(cmd) {
                Err(err) => e.push(format!("licences.apply: {}", err.msg)),
                Ok(v) if v.is_empty() => {
                    e.push("licences.apply: must not be empty when set".into());
                }
                Ok(_) => {}
            }
        }
    }
    if let Some(n) = &site.notify {
        match (&n.webhook, &n.webhook_env) {
            (Some(_), Some(_)) => e.push("notify: set webhook or webhook_env, not both".into()),
            (None, None) if n.enabled => e.push("notify: set webhook or webhook_env".into()),
            _ => {}
        }
        // The URL is a secret: no message here repeats it.
        if let Some(Err(why)) = n.webhook.as_deref().map(crate::notify::check_url) {
            e.push(format!("notify.webhook: {why}"));
        }
        if let Some(v) = n.webhook_env.as_deref().filter(|v| !env_name_ok(v)) {
            e.push(format!("notify.webhook_env: `{v}` is not a variable name"));
        }
        if n.when != "always" && n.when != "problems" {
            e.push(format!(
                "notify.when: expected always or problems, found `{}`",
                n.when
            ));
        }
        if n.timeout_seconds == 0 {
            e.push("notify.timeout_seconds: must be at least 1".into());
        }
        if n.curl.is_empty() {
            e.push("notify.curl: must not be empty".into());
        }
    }
    if let Some(w) = &site.watch {
        if let Some(s) = &w.state_dir {
            check_placeholders("watch.state_dir", s, PER_TARGET, &mut e);
        }
        let paths = w.state_dir.iter().map(|p| ("state_dir", p));
        let paths = paths.chain(w.repository.iter().map(|p| ("repository", p)));
        let paths = paths.chain(w.modules_dirs.iter().map(|p| ("modules_dirs", p)));
        let paths = paths.chain(w.easyconfigs.iter().map(|p| ("easyconfigs", p)));
        for (key, p) in paths {
            if !p.starts_with('/') {
                e.push(format!("watch.{key}: `{p}` is not an absolute path"));
            }
        }
        if let Some(a) = &w.abi_drift {
            if a.enabled && a.probe.is_empty() {
                e.push(
                    "watch.abi_drift.probe: at least one field command is required when enabled"
                        .into(),
                );
            }
            for (field, cmd) in &a.probe {
                if !name_ok(field) {
                    e.push(format!(
                        "watch.abi_drift.probe.{field}: use letters, digits, `.`, `_` and `-`"
                    ));
                }
                match cmd {
                    crate::schema::ProbeCommand::Text(_) => e.push(format!(
                        "watch.abi_drift.probe.{field}: a string, a shell command line, was removed in 0.11.0; eb-pipeline runs no shell: give the program and its arguments as an array, such as [\"ldd\", \"--version\"]"
                    )),
                    crate::schema::ProbeCommand::Argv(v)
                        if v.first().is_none_or(|w| w.trim().is_empty()) =>
                    {
                        e.push(format!(
                            "watch.abi_drift.probe.{field}: command must not be empty"
                        ));
                    }
                    crate::schema::ProbeCommand::Argv(_) => {}
                }
            }
            for (field, providers) in &a.providers {
                if !a.probe.contains_key(field) {
                    e.push(format!(
                        "watch.abi_drift.providers.{field}: no matching probe command in watch.abi_drift.probe"
                    ));
                }
                if providers.is_empty() {
                    e.push(format!(
                        "watch.abi_drift.providers.{field}: at least one easyconfig file name is required"
                    ));
                }
                for p in providers {
                    if p.contains('/') || p.trim().is_empty() {
                        e.push(format!(
                            "watch.abi_drift.providers.{field}: `{p}` is not a file name"
                        ));
                    }
                }
            }
        }
    }
    if let Some(env) = &site.environment {
        for (key, names) in [("refuse", &env.refuse), ("drop", &env.drop)] {
            let mut seen = BTreeSet::new();
            for n in names {
                if !env_name_ok(n) {
                    e.push(format!("environment.{key}: `{n}` is not a variable name"));
                }
                if !seen.insert(n) {
                    e.push(format!("environment.{key}: duplicate variable `{n}`"));
                }
            }
        }
        for n in env.refuse.iter().filter(|n| env.drop.contains(n)) {
            e.push(format!(
                "environment.drop: `{n}` is in environment.refuse too"
            ));
        }
        let mut seen = BTreeSet::new();
        for n in &env.keep {
            if !env_name_ok(n) {
                e.push(format!("environment.keep: `{n}` is not a variable name"));
            }
            if !seen.insert(n) {
                e.push(format!("environment.keep: duplicate variable `{n}`"));
            }
            if env.refuse.contains(n) || env.drop.contains(n) {
                e.push(format!(
                    "environment.keep: `{n}` is in environment.refuse or environment.drop too"
                ));
            }
        }
        for (n, v) in &env.set {
            if !env_name_ok(n) {
                e.push(format!("environment.set: `{n}` is not a variable name"));
            }
            if env.keep.contains(n) || env.refuse.contains(n) || env.drop.contains(n) {
                e.push(format!(
                    "environment.set: `{n}` is in environment.keep, refuse or drop too"
                ));
            }
            if v.contains('\0') {
                e.push(format!("environment.set.{n}: the value holds a NUL byte"));
            }
        }
    }
    if let Some(c) = &site.closure {
        if !matches!(
            c.format.as_str(),
            "tar.zst" | "tar.gz" | "tar" | "zst" | "gz"
        ) {
            e.push(format!(
                "closure.format: expected tar.zst, tar.gz or tar, found `{}`",
                c.format
            ));
        }
        for (key, path) in [
            ("sign_key", &c.sign_key),
            ("allowed_signers", &c.allowed_signers),
            ("ledger_log", &c.ledger_log),
            ("ledger_key", &c.ledger_key),
            ("ledger_head", &c.ledger_head),
            ("ledger_pubkey", &c.ledger_pubkey),
        ] {
            if let Some(p) = path {
                if !p.starts_with('/') {
                    e.push(format!("closure.{key}: `{p}` is not an absolute path"));
                }
            }
        }
        let ledger_set = [
            c.ledger_log.is_some(),
            c.ledger_key.is_some(),
            c.ledger_head.is_some(),
        ];
        if ledger_set.iter().any(|&v| v) && !ledger_set.iter().all(|&v| v) {
            e.push(
                "closure: ledger_log, ledger_key and ledger_head must all be set together".into(),
            );
        }
    }
    if let Some(inv) = site.inventory_on() {
        if inv.out_dir.as_deref().is_none_or(|s| s.trim().is_empty()) {
            e.push("inventory.out_dir is required when inventory.enabled is true".into());
        }
        if let Some(scope) = &inv.scope {
            if !matches!(scope.as_str(), "arch" | "noarch") {
                e.push(format!(
                    "inventory.scope: expected `arch` or `noarch`, found `{scope}`"
                ));
            }
        }
    }
    e
}

impl Site {
    /// Admission section when active.
    pub fn admission_on(&self) -> Option<&Admission> {
        self.admission.as_ref().filter(|a| a.enabled)
    }
    /// Shard section when it plans shards.
    pub fn shards_on(&self) -> Option<&Shards> {
        self.shards.as_ref().filter(|s| s.enabled && s.count >= 2)
    }
    /// Resume section when a run records an input identity.
    pub fn resume_on(&self) -> Option<&Resume> {
        self.resume.as_ref().filter(|r| r.enabled)
    }
    /// Attest section when a plan records an input attestation.
    pub fn attest_on(&self) -> Option<&Attest> {
        self.attest.as_ref().filter(|a| a.enabled)
    }
    /// Sources section when it prefetches.
    pub fn sources_on(&self) -> Option<&Sources> {
        self.sources.as_ref().filter(|s| s.enabled && s.prefetch)
    }
    /// Caches section when active.
    pub fn caches_on(&self) -> Option<&Caches> {
        self.caches.as_ref().filter(|c| c.enabled)
    }
    /// Checks section when active.
    pub fn checks_on(&self) -> Option<&Checks> {
        self.checks.as_ref().filter(|c| c.enabled)
    }
    /// Logs section when active.
    pub fn logs_on(&self) -> Option<&Logs> {
        self.logs.as_ref().filter(|l| l.enabled)
    }
    /// The `build_wrappers` command of the line building `easyconfig`, by
    /// its file name.
    pub fn build_wrapper(&self, easyconfig: &str) -> Option<&[String]> {
        let name = Path::new(easyconfig).file_name()?.to_str()?;
        self.build_wrappers.get(name).map(Vec::as_slice)
    }
    /// Rebuild section when active and `staged` is set in it or on a target.
    pub fn rebuild_on(&self) -> Option<&Rebuild> {
        self.rebuild.as_ref().filter(|r| {
            r.enabled && (r.staged || self.targets.iter().any(|t| t.staged == Some(true)))
        })
    }
    /// Licences section when active and enforced.
    pub fn licences_on(&self) -> Option<&Licences> {
        self.licences.as_ref().filter(|l| l.enabled && l.enforce)
    }
    /// `[modules.eessi]` when active.
    pub fn eessi_on(&self) -> Option<&Eessi> {
        self.modules.eessi.as_ref().filter(|e| e.enabled)
    }
    /// `[notify]` when active.
    pub fn notify_on(&self) -> Option<&Notify> {
        self.notify.as_ref().filter(|n| n.enabled)
    }
    /// `[sbom]` when active.
    pub fn sbom_on(&self) -> Option<&Sbom> {
        self.sbom.as_ref().filter(|s| s.enabled)
    }
    /// `[closure]` when active.
    pub fn closure_on(&self) -> Option<&Closure> {
        self.closure.as_ref().filter(|c| c.enabled)
    }
    /// `[watch]` when active.
    pub fn watch_on(&self) -> Option<&Watch> {
        self.watch.as_ref().filter(|w| w.enabled)
    }
    /// `[inventory]` when active.
    pub fn inventory_on(&self) -> Option<&Inventory> {
        self.inventory.as_ref().filter(|i| i.enabled)
    }
    /// The target called `name`.
    ///
    /// # Errors
    ///
    /// A usage [`Fail`] that lists the known targets when none has the name.
    pub fn target(&self, name: &str) -> Result<&Target, Fail> {
        self.targets.iter().find(|t| t.name == name).ok_or_else(|| {
            Fail::usage(format!(
                "unknown target `{name}`; known: {}",
                self.targets
                    .iter()
                    .map(|t| t.name.as_str())
                    .collect::<Vec<_>>()
                    .join(", ")
            ))
        })
    }
    /// The `{project}` of job names: `site.project`, else `site.name`.
    pub fn project(&self) -> &str {
        self.site.project.as_deref().unwrap_or(&self.site.name)
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod override_tests {
    use super::*;
    use std::os::unix::ffi::OsStringExt;

    const BASE: &str = include_str!("../templates/small-cluster.toml");

    fn set(pairs: &[(&str, &str)]) -> Result<Site, Fail> {
        let v: Vec<(String, String)> = pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        parse_with_overrides(BASE, &v)
    }

    #[test]
    fn no_overrides_is_plain_parse() {
        let a = set(&[]).unwrap();
        let b = parse(BASE).unwrap();
        assert_eq!(
            serde_json::to_string(&a).unwrap(),
            serde_json::to_string(&b).unwrap()
        );
    }

    #[test]
    fn sets_strings_and_arrays() {
        let s = set(&[
            ("EB_PIPELINE__FILESYSTEMS__SCRATCH", "/scratch/other"),
            (
                "EB_PIPELINE__FILESYSTEMS__SOURCE_PATHS",
                r#"["/opt/a", "/opt/b"]"#,
            ),
            ("EB_PIPELINE__SITE__STACK_GENERATION", "2027a"),
        ])
        .unwrap();
        assert_eq!(s.filesystems.scratch, "/scratch/other");
        assert_eq!(s.filesystems.source_paths, vec!["/opt/a", "/opt/b"]);
        assert_eq!(s.site.stack_generation.as_deref(), Some("2027a"));
    }

    fn set_over(env_overrides: &str, pairs: &[(&str, &str)]) -> Result<Site, Fail> {
        let text = BASE.replacen(
            "[site]\n",
            &format!("[site]\nenv_overrides = {env_overrides}\n"),
            1,
        );
        assert_ne!(text, BASE, "the template has a [site] table");
        let v: Vec<(String, String)> = pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        parse_with_overrides(&text, &v)
    }

    #[test]
    fn env_overrides_all_is_the_default_and_none_refuses_every_variable() {
        assert_eq!(
            parse(BASE).unwrap().site.env_overrides,
            EnvOverrides::Mode("all".into())
        );
        let s = set_over(
            "\"all\"",
            &[("EB_PIPELINE__MODULES__LMOD_CMD", "/tmp/lmod")],
        )
        .unwrap();
        assert_eq!(s.modules.lmod_cmd.as_deref(), Some("/tmp/lmod"));

        // Without a variable the file loads as it is.
        assert!(set_over("\"none\"", &[]).is_ok());
        for name in [
            "EB_PIPELINE__MODULES__LMOD_CMD",
            "EB_PIPELINE__SITE__TOOLS__EB_STACK__BIN",
            "EB_PIPELINE__FILESYSTEMS__INSTALL_ROOT",
            "EB_PIPELINE__SITE__NAME",
        ] {
            let err = set_over("\"none\"", &[(name, "/tmp/x")]).unwrap_err();
            assert_eq!(err.code, 2, "{name}");
            assert_eq!(
                err.msg,
                format!("{name}: site.env_overrides = \"none\" in the site file allows no EB_PIPELINE__* variable; unset it")
            );
        }
    }

    #[test]
    fn env_overrides_as_a_list_allows_those_keys_only() {
        let list = "[\"filesystems.scratch\", \"logs.rotate.delete_after_days\"]";
        let s = set_over(
            list,
            &[
                ("EB_PIPELINE__FILESYSTEMS__SCRATCH", "/scratch/x"),
                ("EB_PIPELINE__LOGS__ROTATE__DELETE_AFTER_DAYS", "9"),
            ],
        )
        .unwrap();
        assert_eq!(s.filesystems.scratch, "/scratch/x");

        // One variable outside the list refuses the load, and names itself.
        let err = set_over(
            list,
            &[
                ("EB_PIPELINE__FILESYSTEMS__SCRATCH", "/scratch/x"),
                ("EB_PIPELINE__MODULES__LMOD_CMD", "/tmp/init.sh"),
            ],
        )
        .unwrap_err();
        assert_eq!(err.code, 2);
        assert_eq!(
            err.msg,
            "EB_PIPELINE__MODULES__LMOD_CMD: site.env_overrides in the site file does not list `modules.lmod_cmd`; unset the variable or list the key"
        );
        // A key is matched whole: a listed table does not allow its keys.
        assert!(set_over(
            "[\"filesystems\"]",
            &[("EB_PIPELINE__FILESYSTEMS__SCRATCH", "/x")]
        )
        .is_err());
        assert!(set_over("[]", &[("EB_PIPELINE__FILESYSTEMS__SCRATCH", "/x")]).is_err());
    }

    #[test]
    fn no_variable_sets_env_overrides_and_a_bad_value_never_means_all() {
        for mode in ["\"none\"", "\"all\"", "[\"site.env_overrides\"]"] {
            let err = set_over(mode, &[("EB_PIPELINE__SITE__ENV_OVERRIDES", "all")]).unwrap_err();
            assert_eq!(
                err.msg,
                "EB_PIPELINE__SITE__ENV_OVERRIDES: site.env_overrides is set in the site file only",
                "{mode}"
            );
        }
        for bad in ["\"some\"", "7", "[7]", "true"] {
            let err = set_over(bad, &[("EB_PIPELINE__SITE__NAME", "x")]).unwrap_err();
            assert_eq!(err.code, 2, "{bad}");
            assert!(
                err.msg.starts_with("site.env_overrides: expected"),
                "{bad}: {}",
                err.msg
            );
        }
    }

    #[test]
    fn check_validates_env_overrides() {
        let with = |v: &str| {
            parse(&BASE.replacen("[site]\n", &format!("[site]\nenv_overrides = {v}\n"), 1)).unwrap()
        };
        for good in [
            "\"all\"",
            "\"none\"",
            "[]",
            "[\"filesystems.scratch\", \"site.tools.eb_stack.bin\"]",
        ] {
            let errors = validate(&with(good), None);
            assert!(
                !errors.iter().any(|x| x.starts_with("site.env_overrides")),
                "{good}: {errors:?}"
            );
        }
        let errors = validate(&with("\"some\""), None);
        assert!(
            errors.contains(&"site.env_overrides: expected \"all\", \"none\" or an array of dotted keys, found `some`".to_string()),
            "{errors:?}"
        );
        let errors = validate(
            &with("[\"FILESYSTEMS__SCRATCH\", \"a..b\", \"site.env_overrides\"]"),
            None,
        );
        for k in ["FILESYSTEMS__SCRATCH", "a..b"] {
            assert!(
                errors.contains(&format!("site.env_overrides: `{k}` is not a dotted key in lowercase, such as `filesystems.scratch`")),
                "{k}: {errors:?}"
            );
        }
        assert!(
            errors.contains(
                &"site.env_overrides: `site.env_overrides` is set in the site file only"
                    .to_string()
            ),
            "{errors:?}"
        );
    }

    #[test]
    fn refuses_unknown_key_and_wrong_type() {
        assert_eq!(
            set(&[("EB_PIPELINE__SITE__NO_SUCH", "x")])
                .unwrap_err()
                .code,
            2
        );
        assert_eq!(
            set(&[("EB_PIPELINE__FILESYSTEMS__SOURCE_PATHS", "7")])
                .unwrap_err()
                .code,
            2
        );
    }

    #[test]
    fn refuses_tables_arrays_of_tables_and_bad_names() {
        for (k, v) in [
            ("EB_PIPELINE__TARGETS__NAME", "x"),
            ("EB_PIPELINE__TARGETS", "x"),
            ("EB_PIPELINE__SITE", "x"),
            ("EB_PIPELINE__SITE____NAME", "x"),
            ("EB_PIPELINE__SITE__NA-ME", "x"),
        ] {
            assert_eq!(set(&[(k, v)]).unwrap_err().code, 2, "{k}");
        }
    }

    #[test]
    fn order_of_the_environment_does_not_matter() {
        let a = set(&[
            ("EB_PIPELINE__SITE__NAME", "one"),
            ("EB_PIPELINE__SITE__PROJECT", "p"),
        ])
        .unwrap();
        let b = set(&[
            ("EB_PIPELINE__SITE__PROJECT", "p"),
            ("EB_PIPELINE__SITE__NAME", "one"),
        ])
        .unwrap();
        assert_eq!(
            serde_json::to_string(&a).unwrap(),
            serde_json::to_string(&b).unwrap()
        );
    }

    #[test]
    fn an_unrelated_non_unicode_environment_value_does_not_break_loading() {
        const CHILD: &str = "EB_PIPELINE_PM102_NON_UNICODE_CHILD";
        if std::env::var_os(CHILD).is_some() {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("site.toml");
            std::fs::write(&path, BASE).unwrap();
            load(&path).unwrap();
            return;
        }

        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "site::override_tests::an_unrelated_non_unicode_environment_value_does_not_break_loading",
                "--nocapture",
            ])
            .env(CHILD, "1")
            .env(
                "EB_PIPELINE_PM102_UNRELATED",
                std::ffi::OsString::from_vec(vec![0xff]),
            )
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn an_override_keeps_a_whole_number_past_i64_max() {
        let text = format!("{BASE}\n[rebuild]\nlock_timeout = 18446744073709551615\n");
        let plain = parse(&text).unwrap();
        assert_eq!(plain.rebuild.unwrap().lock_timeout, u64::MAX);

        let kept = parse_with_overrides(
            &text,
            &[(
                "EB_PIPELINE__FILESYSTEMS__SCRATCH".to_string(),
                "/scratch/other".to_string(),
            )],
        )
        .unwrap();
        assert_eq!(kept.filesystems.scratch, "/scratch/other");
        assert_eq!(kept.rebuild.unwrap().lock_timeout, u64::MAX);

        let set = set(&[("EB_PIPELINE__REBUILD__LOCK_TIMEOUT", "18446744073709551615")]).unwrap();
        assert_eq!(set.rebuild.unwrap().lock_timeout, u64::MAX);
    }
}

#[cfg(test)]
mod validation_tests {
    use super::*;

    #[test]
    fn environment_maps_reject_names_the_process_cannot_export() {
        let mut parsed = parse(include_str!("../templates/small-cluster.toml")).unwrap();
        parsed
            .scheduler
            .env
            .insert("BAD=NAME".into(), "value".into());

        let errors = validate(&parsed, None);
        assert!(
            errors.contains(
                &"scheduler.env: `BAD=NAME` is not an environment variable name".to_string()
            ),
            "{errors:?}"
        );
    }

    #[test]
    fn list_policy_keys_are_checked() {
        let base = include_str!("../templates/small-cluster.toml");
        let with = |table: &str| parse(&format!("{base}\n[list]\n{table}\n")).unwrap();

        let good = with(
            "allowed_options = [\"--rebuild\", \"-f\", \"--force\"]\neasyconfig_trees = [\"/opt/site/easyconfigs\"]",
        );
        let errors = validate(&good, None);
        assert!(!errors.iter().any(|x| x.starts_with("list.")), "{errors:?}");
        let empty = with("allowed_options = []\neasyconfig_trees = []");
        let errors = validate(&empty, None);
        assert!(!errors.iter().any(|x| x.starts_with("list.")), "{errors:?}");

        let bad = with(
            "allowed_options = [\"rebuild\", \"--hooks=x\", \"--\", \"-\", \"-fr\", \"--a b\"]\neasyconfig_trees = [\"easyconfigs\", \"/opt/../etc\"]",
        );
        let errors = validate(&bad, None);
        for name in ["rebuild", "--hooks=x", "--", "-", "-fr", "--a b"] {
            assert!(
                errors.contains(&format!(
                    "list.allowed_options: `{name}` is not an option name with its leading dashes and without a value, such as `--rebuild` or `-f`"
                )),
                "{name}: {errors:?}"
            );
        }
        for tree in ["easyconfigs", "/opt/../etc"] {
            assert!(
                errors.contains(&format!(
                    "list.easyconfig_trees: `{tree}` is not an absolute path without `..`"
                )),
                "{tree}: {errors:?}"
            );
        }
    }

    #[test]
    fn a_site_without_the_list_table_has_no_line_policy() {
        let parsed = parse(include_str!("../templates/small-cluster.toml")).unwrap();
        assert_eq!(parsed.list, None);
    }

    #[test]
    fn duplicate_shard_module_sources_are_refused() {
        let text = include_str!("../templates/eessi-site.toml")
            .replace(
                "installed_modules_dirs = [\"/opt/eb/noarch/modules/all\"]",
                "installed_modules_dirs = [\"/opt/eb/noarch/modules/all\", \"/opt/eb/noarch/modules/all\"]",
            )
            .replace(
                "installed_modules_dirs_from_env = [\"SITE_INSTALLED_MODULES\"]",
                "installed_modules_dirs_from_env = [\"SITE_INSTALLED_MODULES\", \"SITE_INSTALLED_MODULES\"]",
            );
        let parsed = parse(&text).unwrap();
        let errors = validate(&parsed, None);
        assert!(
            errors.contains(
                &"shards.installed_modules_dirs: duplicate path `/opt/eb/noarch/modules/all`"
                    .to_string()
            ),
            "{errors:?}"
        );
        assert!(
            errors.contains(
                &"shards.installed_modules_dirs_from_env: duplicate variable `SITE_INSTALLED_MODULES`"
                    .to_string()
            ),
            "{errors:?}"
        );
    }

    #[test]
    fn invalid_prelude_batching_and_concurrency_are_refused() {
        // Invalid `prelude_batching` is rejected at parse time by the typed enum.
        let bad_mode = include_str!("../templates/eessi-site.toml")
            .replace("[shards]", "[shards]\nprelude_batching = \"bogus\"");
        assert!(parse(&bad_mode).is_err());

        let mut parsed = parse(include_str!("../templates/eessi-site.toml")).unwrap();
        parsed.shards.as_mut().unwrap().prelude_concurrency = 0;
        let errors = validate(&parsed, None);
        assert!(
            errors
                .iter()
                .any(|m| m.contains("shards.prelude_concurrency")),
            "{errors:?}"
        );
    }
}

#[cfg(test)]
mod route_doc_tests {
    use super::*;
    use std::collections::BTreeSet;

    /// The placeholders that the schema text of a route key names.
    fn named(key: &str) -> BTreeSet<&'static str> {
        let doc = Route::FIELDS.iter().find(|f| f.key == key).unwrap().doc;
        let mut out = BTreeSet::new();
        let mut rest = doc;
        while let Some(i) = rest.find('{') {
            let j = rest[i..].find('}').unwrap();
            out.insert(&rest[i + 1..i + j]);
            rest = &rest[i + j + 1..];
        }
        out
    }

    #[test]
    fn route_texts_name_the_placeholders_check_accepts() {
        assert_eq!(named("args"), ROUTE_ALL.iter().copied().collect());
        assert_eq!(named("shares_ro"), ROUTE_BASIC.iter().copied().collect());
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod build_type_tests {
    use super::*;

    const SITE: &str = r#"
schema_version = 1
kind = "site"
[site]
name = "t"
[scheduler]
kind = "local"
[scheduler.env]
EASYBUILD_ROBOT_PATHS = "/prod/configs:"
[[targets]]
name = "a"
site_prefix = "/prod/a"
software_root = "/prod/sw"
modules_root = "/prod/sw"
[[targets]]
name = "b"
[targets.fetch_profile]
software_prefix = "/prod/a"
[filesystems]
scratch = "/s"
tmp = "/t"
build_path = "/b"
install_root = "/prod/sw"
log_root = "/prod/logs"
read_only_installdir = true
configs_repo = "/prod/configs"
[shards]
easyconfigs = ["/prod/configs"]
[rebuild]
prepare = "/prod/configs/bin/prepare"
[build_types.test]
install_root = "/test/sw"
refuse_text = ["/prod/"]
[build_types.test.set]
"filesystems.log_root" = "/test/logs"
"filesystems.read_only_installdir" = false
"filesystems.configs_repo" = "/test/configs"
"#;

    fn vars(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
        pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect()
    }

    /// A real directory for the configs repository of the build type, and
    /// the site file that names it; the directory's physical path.
    fn site_with_test_configs() -> (tempfile::TempDir, String, String) {
        let d = tempfile::tempdir().unwrap();
        let real = std::fs::canonicalize(d.path()).unwrap();
        let real = real.to_str().unwrap().to_string();
        (d, SITE.replace("/test/configs", &real), real)
    }

    #[test]
    fn a_build_type_moves_every_root_and_the_recipes() {
        let (_d, site, configs) = site_with_test_configs();
        let s = parse_for(&site, &[], Some("test")).unwrap();
        assert_eq!(s.filesystems.install_root, "/test/sw");
        assert_eq!(s.filesystems.log_root, "/test/logs");
        assert!(!s.filesystems.read_only_installdir);
        assert_eq!(
            s.filesystems.configs_repo.as_deref(),
            Some(configs.as_str())
        );
        assert_eq!(s.targets[0].site_prefix.as_deref(), Some("/test/sw"));
        assert_eq!(s.targets[0].software_root.as_deref(), Some("/test/sw"));
        assert_eq!(s.targets[0].modules_root.as_deref(), Some("/test/sw"));
        assert_eq!(
            s.targets[1].site_prefix, None,
            "a key the target does not set stays unset"
        );
        let shards = serde_json::to_value(&s.shards).unwrap();
        assert_eq!(shards["easyconfigs"][0], configs.as_str());
        assert_eq!(
            s.scheduler
                .env
                .get("EASYBUILD_ROBOT_PATHS")
                .map(String::as_str),
            Some(format!("{configs}:").as_str())
        );
        assert!(validate(&s, None).is_empty(), "{:?}", validate(&s, None));
    }

    #[test]
    fn without_the_build_type_the_file_is_as_written() {
        let s = parse_for(SITE, &[], Some("nextProduction")).unwrap();
        assert_eq!(s.filesystems.install_root, "/prod/sw");
        let plain = parse(SITE).unwrap();
        assert_eq!(
            serde_json::to_string(&s).unwrap(),
            serde_json::to_string(&plain).unwrap()
        );
    }

    #[test]
    fn a_variable_wins_over_the_build_type_and_rebases_from_the_file() {
        let (d, site, _) = site_with_test_configs();
        let checkout = d.path().join("checkout");
        std::fs::create_dir(&checkout).unwrap();
        let link = d.path().join("link");
        std::os::unix::fs::symlink(&checkout, &link).unwrap();
        let s = parse_for(
            &site,
            &vars(&[(
                "EB_PIPELINE__FILESYSTEMS__CONFIGS_REPO",
                link.to_str().unwrap(),
            )]),
            Some("test"),
        )
        .unwrap();
        // The checkout is named through a link; every value gets its physical path.
        let real = std::fs::canonicalize(&checkout).unwrap();
        let real = real.to_str().unwrap();
        assert_eq!(s.filesystems.configs_repo.as_deref(), Some(real));
        let shards = serde_json::to_value(&s.shards).unwrap();
        assert_eq!(shards["easyconfigs"][0], real);
        let rebuild = serde_json::to_value(&s.rebuild).unwrap();
        assert_eq!(rebuild["prepare"], format!("{real}/bin/prepare"));
        // Without the build type: a path that only starts with the same
        // letters as the tree stays.
        let sibling = site.replace(
            "prepare = \"/prod/configs/bin/prepare\"",
            "prepare = \"/prod/configs-other/bin/prepare\"",
        );
        let s = parse_for(
            &sibling,
            &vars(&[(
                "EB_PIPELINE__FILESYSTEMS__CONFIGS_REPO",
                link.to_str().unwrap(),
            )]),
            None,
        )
        .unwrap();
        let rebuild = serde_json::to_value(&s.rebuild).unwrap();
        assert_eq!(rebuild["prepare"], "/prod/configs-other/bin/prepare");
        assert_eq!(
            s.scheduler
                .env
                .get("EASYBUILD_ROBOT_PATHS")
                .map(String::as_str),
            Some(format!("{real}:").as_str())
        );
        let e = parse_for(
            &site,
            &vars(&[(
                "EB_PIPELINE__FILESYSTEMS__CONFIGS_REPO",
                "/no/such/checkout",
            )]),
            None,
        )
        .unwrap_err();
        assert!(
            e.msg.contains("cannot resolve /no/such/checkout"),
            "{}",
            e.msg
        );
    }

    #[test]
    fn a_production_path_left_behind_is_refused_with_its_key() {
        let (_d, site, _) = site_with_test_configs();
        let text = site.replace("\"filesystems.log_root\" = \"/test/logs\"\n", "");
        let e = parse_for(&text, &[], Some("test")).unwrap_err();
        assert!(e.msg.contains("filesystems.log_root"), "{}", e.msg);
        assert!(e.msg.contains("/prod/"), "{}", e.msg);
    }

    #[test]
    fn a_build_type_does_not_set_the_override_policy_or_reach_into_targets() {
        for key in [
            "site.env_overrides",
            "build_types.x.install_root",
            "targets.name",
        ] {
            let text = SITE.replace(
                "[build_types.test.set]\n",
                &format!("[build_types.test.set]\n\"{key}\" = \"x\"\n"),
            );
            assert!(parse_for(&text, &[], Some("test")).is_err(), "{key}");
        }
    }
}
