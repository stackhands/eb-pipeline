//! `run` against stub tool binaries written into a temporary directory.
#![allow(clippy::disallowed_methods)]

mod common;

use common::{hold_lock, kill_and_reap, write_exec};
use serde_json::Value;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const EB_STACK: &str = r#"#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-stack 0.7.4"; exit 0;; esac
[ "$1" = stack ] || exit 64
sub="$2"; shift 2
echo "$sub $*" >> "$D/eb-stack.calls"
case "$sub" in
  oom)
    plan=""; node=""
    while [ $# -gt 0 ]; do
      [ "$1" = --easystack ] && plan="$2"
      [ "$1" = --node ] && node="$2"
      shift
    done
    cp "$plan" "$D/oom-plan.yml"
    echo "$node" > "$D/oom.node"
    [ -n "${STUB_OOM_EXIT:-}" ] && exit "$STUB_OOM_EXIT"
    [ -n "${STUB_OOM_OUTPUT:-}" ] && { printf '%s\n' "$STUB_OOM_OUTPUT"; exit 0; }
    echo "oom=${STUB_OOM_COUNT:-0} fits=0 builds=2 nodes=1"
    exit 0;;
  admit)
    n=$(cat "$D/admit.count" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$D/admit.count"
    if [ -n "${STUB_ADMIT_FAIL_EXIT:-}" ] && [ "$n" -le "${STUB_ADMIT_FAIL_UNTIL:-1000}" ]; then
      echo "srun: error: Unable to create step for job 1: Job/step already completing or completed" >&2
      [ -n "${STUB_ADMIT_FAIL_JSON:-}" ] && printf '%s\n' "$STUB_ADMIT_FAIL_JSON"
      exit "$STUB_ADMIT_FAIL_EXIT"
    fi
    ok="${STUB_ADMIT_OK_AT:-1}"
    if [ "$ok" -gt 0 ] && [ "$n" -ge "$ok" ]; then
      res=""; job=""
      while [ $# -gt 0 ]; do
        case "$1" in --reservations) res="$2";; --job) job="$2";; esac
        shift
      done
      if [ -d "$res" ]; then
        if [ -e "$res/$job.json" ]; then echo held >> "$D/admit.saw"; else echo free >> "$D/admit.saw"; fi
        ph=""; [ -n "${STUB_ADMIT_PHASE:-}" ] && ph=",\"phase\":\"$STUB_ADMIT_PHASE\""
        echo "{\"job\":\"$job\",\"footprint\":1,\"ts\":\"2026-01-01T00:00:00Z\"$ph}" > "$res/$job.json"
        [ -n "${STUB_READY_FIFO:-}" ] && printf x > "$STUB_READY_FIFO"
      fi
      echo "{\"admitted\":true,\"attempt\":$n}"; exit 0
    fi
    echo "{\"admitted\":false,\"attempt\":$n}"
    [ -n "${STUB_ADMIT_TRAILER:-}" ] && printf '%s\n' "$STUB_ADMIT_TRAILER"
    exit 78;;
  shard)
    echo "${EASYBUILD_FILTER_DEPS:-}" > "$D/shard.filterdeps"
    case "${STUB_SHARD:-ok}" in unsharded) exit 3;; fail) exit 1;; esac
    [ -n "${STUB_SHARD_EXIT:-}" ] && exit "$STUB_SHARD_EXIT"
    out=""; bl=""
    while [ $# -gt 0 ]; do
      [ "$1" = --out-dir ] && out="$2"
      [ "$1" = --build-list ] && bl="$2"
      if [ "$1" = --installed-modules-dir ] && [ ! -d "$2" ]; then
        echo "error: --installed-modules-dir $2: No such file or directory (os error 2)" >&2; exit 2
      fi
      shift
    done
    mkdir -p "$out"
    if [ -n "$bl" ]; then echo "$bl" > "$D/shard.listpath"; cat "$bl" > "$D/shard.listtext" 2>/dev/null; fi
    if [ "${STUB_SHARD:-ok}" = fromlist ]; then
      : > "$out/shard-01.list"; : > "$out/shard-02.list"; i=0
      while IFS= read -r l; do
        i=$((i+1)); echo "$l" >> "$out/shard-0$(( (i-1) % 2 + 1 )).list"
      done < "$bl"
      echo '{"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
      exit 0
    fi
    printf 'Foo-1.0-foss-2025a.eb\n' > "$out/shard-01.list"
    printf 'Bar-2.0-foss-2025a.eb\n' > "$out/shard-02.list"
    if [ "${STUB_SHARD:-ok}" = cpu ]; then
      printf 'Pre-1.0-foss-2025a.eb\n' > "$out/cpu.list"
      echo '{"cpu_prerequisites":{"file":"cpu.list","inode_footprint":5},"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
      exit 0
    fi
    echo '{"prelude":{"file":null},"shards":[{"name":"shard-01","file":"shard-01.list","inode_footprint":111},{"name":"shard-02","file":"shard-02.list","inode_footprint":222}]}' > "$out/plan.json"
    exit 0;;
esac
exit 64
"#;

const EB: &str = r#"#!/bin/sh
D="${STUB_DIR:?}"
# A probe, `--missing-modules`: every easyconfig on the command line is
# missing, or those of STUB_EB_MISSING, comma-separated, `none` for none.
case " $* " in *" --missing-modules "*)
  echo "$*" >> "$D/eb.probes"
  if [ -n "${STUB_EB_MISSING:-}" ]; then
    list=$(echo "$STUB_EB_MISSING" | tr , ' '); [ "$list" = none ] && list=
  else
    list=; for a in "$@"; do case "$a" in *.eb) list="$list $a";; esac; done
  fi
  echo "== found missing modules"
  for f in $list; do echo " * ${f%.eb} ($f)"; done
  exit 0;;
esac
ec="$1"; stem="${ec%.eb}"
echo "$*" >> "$D/eb.calls"
case " $* " in *" --fetch "*) kind=fetch;; *) kind=build;; esac
env | grep '^EB_PIPELINE_\|^EASYBUILD_\|^ROUTE_' | sort > "$D/env.$kind.$stem"
if [ -n "${STUB_EB_PIPELINE:-}" ]; then
  (cd / && "$STUB_EB_PIPELINE" targets) > "$D/targets.$stem" 2>&1 || exit 1
fi
if [ -n "${STUB_EB_DESCENDANT:-}" ]; then
  "$D/descendant" &
  pid=$!
  echo "$pid" > "$D/descendant.pid"
  echo started > "$D/started"
  wait "$pid"
  exit 0
fi
if [ -n "${STUB_EB_DELAY:-}" ]; then sleep "$STUB_EB_DELAY"; fi
if [ -n "${STUB_EB_SLEEP:-}" ]; then
  echo started > "$D/started"
  [ -n "${STUB_READY_FIFO:-}" ] && printf x > "$STUB_READY_FIFO"
  trap 'echo term > "$D/termed"; kill $pid 2>/dev/null; exit 0' TERM
  i=0
  while [ -d "$D" ] && [ $i -lt 300 ]; do
    sleep 0.1 &
    pid=$!
    wait $pid
    i=$((i + 1))
  done
  exit 0
fi
# STUB_EB_DOWNLOAD: a fetch writes s/<stem>.tar.gz under the first entry of
# EASYBUILD_SOURCEPATH, as EasyBuild downloads, and records that entry.
if [ "$kind" = fetch ] && [ -n "${STUB_EB_DOWNLOAD:-}" ]; then
  first="${EASYBUILD_SOURCEPATH%%:*}"
  echo "$first" > "$D/fetch.first.$stem"
  mkdir -p "$first/s"
  echo downloaded > "$first/s/$stem.tar.gz"
fi
case ",${STUB_EB_FAIL:-}," in *",$stem,"*) echo "ERROR: $stem failed"; exit 1;; esac
# STUB_EB_INSTALLS names the module file a build installs, under
# install/modules/all; STUB_EB_CODE is the build's exit code.
if [ "$kind" = build ] && [ -n "${STUB_EB_INSTALLS:-}" ]; then
  mkdir -p "$(dirname "$D/install/modules/all/$STUB_EB_INSTALLS")"
  echo '-- module' > "$D/install/modules/all/$STUB_EB_INSTALLS"
fi
[ "$kind" = build ] && exit "${STUB_EB_CODE:-0}"
exit 0
"#;

const ROUTE: &str = r#"#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/route.calls"
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
exec "$@"
"#;

/// `--version` and `--help` of a stub eb-keep-logs, which records the TZ of
/// each `--help` in keeplogs.help. STUB_KEEP_LOGS_HELP `lock`, the default,
/// lists `--lock-timeout`; `none` does not, and refuses the option with
/// exit 2, as eb-keep-logs 0.2.1 does; `fail` exits 1.
const KEEP_LOGS_PROBES: &str = r#"case "$1" in
  --version) echo "eb-keep-logs 0.2.0"; exit 0;;
  -h|--help)
    echo "${TZ:-unset}" >> "$STUB_DIR/keeplogs.help"
    case "${STUB_KEEP_LOGS_HELP:-lock}" in
      lock) echo "  eb-keep-logs rotate ROOT --compress-after DAYS [--delete-after DAYS] [--lock-timeout SECONDS]";;
      none) echo "  eb-keep-logs rotate ROOT --compress-after DAYS [--delete-after DAYS]";;
      *) exit 1;;
    esac
    exit 0;;
esac
if [ "${STUB_KEEP_LOGS_HELP:-lock}" = none ]; then
  for a in "$@"; do
    case "$a" in --lock-timeout*) echo "eb-keep-logs: unknown option $a" >&2; exit 2;; esac
  done
fi
"#;

/// A stub eb-keep-logs that answers `--version` and `--help`, then runs `body`.
fn keep_logs(body: &str) -> String {
    format!("#!/bin/sh\n{KEEP_LOGS_PROBES}{body}")
}

const KEEP_LOGS: &str = r#"D="${STUB_DIR:?}"
echo "$*" >> "$D/keeplogs.calls"
exit 0
"#;

const STAGED: &str = r#"#!/bin/sh
D="${STUB_DIR:?}"
case "$1" in --version) echo "eb-staged-rebuild 1.4.0"; exit 0;; esac
echo "$*" >> "$D/staged.calls"
id=""; root=""; sw=""; wait=""; prev=""
for a in "$@"; do
  case "$prev" in
    --run-id) id="$a";; --state-root) root="$a";; --software) sw="$a";; --lock-timeout) wait="$a";;
  esac
  prev="$a"
done
# With STUB_STAGED_LOCKS set, take the state root's lock as the tool does,
# waiting --lock-timeout. STUB_STAGED_LOCK names another lock instead, such
# as a ledger's, which the tool takes without waiting.
if [ -n "${STUB_STAGED_LOCKS:-}" ]; then
  root="${root:-${EB_STAGED_REBUILD_STATE_ROOT:-$(dirname "$sw")/.eb-staged-rebuild}}"
  lock="${STUB_STAGED_LOCK:-$root/.lock}"
  [ -n "${STUB_STAGED_LOCK:-}" ] && wait=0
  mkdir -p "$(dirname "$lock")"
  exec 9>>"$lock"
  case "$wait" in
    "") flock -w 30 9 || { echo "stub: no --lock-timeout, gave up after 30 s" >&2; exit 99; } ;;
    0) flock -n 9 ;;
    *) flock -w "$wait" 9 ;;
  esac || { echo "eb-staged-rebuild: another eb-staged-rebuild holds the lock at $lock" >&2; exit 2; }
fi
if grep -qxF -- "$id" "$D/staged.runs" 2>/dev/null; then
  echo "run $id already exists; resume it or choose another --run-id" >&2; exit 2
fi
echo "$id" >> "$D/staged.runs"
exit "${STUB_STAGED_CODE:-0}"
"#;

struct Env {
    dir: tempfile::TempDir,
    site: PathBuf,
    stubs: PathBuf,
}

fn setup(extra_site: &str) -> Env {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let stubs = root.join("stubs");
    std::fs::create_dir(&stubs).unwrap();
    let keep_logs = keep_logs(KEEP_LOGS);
    for (n, t) in [
        ("eb-stack", EB_STACK),
        ("eb", EB),
        ("route", ROUTE),
        ("eb-keep-logs", &keep_logs),
        ("eb-staged-rebuild", STAGED),
    ] {
        write_exec(&stubs.join(n), t);
    }
    let r = root.display();
    let s = stubs.display();
    let site = format!(
        r#"
schema_version = 1
kind = "site"
[site]
name = "t"
[site.tools.eb_stack]
bin = "{s}/eb-stack"
min_version = "0.7.0"
[site.tools.eb_keep_logs]
bin = "{s}/eb-keep-logs"
min_version = "0.2"
[site.tools.eb_staged_rebuild]
bin = "{s}/eb-staged-rebuild"
[scheduler]
kind = "local"
[[targets]]
name = "cpu"
[filesystems]
scratch = "{r}/scratch"
tmp = "{r}/tmp"
build_path = "{r}/build"
install_root = "{r}/install"
log_root = "{r}/logs"
[modules]
init = []
[logs]
keep_failed = true
{extra_site}
"#
    );
    let site_path = root.join("site.toml");
    std::fs::write(&site_path, site).unwrap();
    Env {
        dir,
        site: site_path,
        stubs,
    }
}

fn use_eb_stack_from_path(env: &Env) {
    let configured = format!(
        "[site.tools.eb_stack]\nbin = \"{}/eb-stack\"\nmin_version = \"0.7.0\"\n",
        env.stubs.display()
    );
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace(&configured, "");
    std::fs::write(&env.site, text).unwrap();
}

struct Out {
    code: i32,
    stdout: Vec<u8>,
    stderr: String,
    result: Option<Value>,
}

fn driver(env: &Env, list: &str, vars: &[(&str, &str)], extra: &[&str]) -> std::process::Child {
    driver_named(env, "list.txt", list, vars, extra)
}

/// `driver` with the list in the file `name`.
fn driver_named(
    env: &Env,
    name: &str,
    list: &str,
    vars: &[(&str, &str)],
    extra: &[&str],
) -> std::process::Child {
    let root = env.dir.path();
    let list_path = root.join(name);
    std::fs::write(&list_path, list).unwrap();
    let path = format!(
        "{}:{}",
        env.stubs.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
    c.args(["run", "--site"])
        .arg(&env.site)
        .arg("--list")
        .arg(&list_path)
        .args([
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "r1",
        ]);
    if !extra.contains(&"--log-stamp") {
        c.args(["--log-stamp", "20260101_000000"]);
    }
    c.arg("--result")
        .arg(root.join("result.json"))
        .args(extra)
        .env("PATH", path)
        .env("STUB_DIR", root)
        .env("SLURM_JOB_ID", "12345")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if vars.iter().any(|(name, _)| *name == "DRIVER_CLOSED_STDOUT") {
        c.stdout(common::closed_stdout());
    }
    if let Some((_, value)) = vars.iter().find(|(name, _)| *name == "DRIVER_UMASK") {
        let mode = u32::from_str_radix(value, 8).unwrap();
        // SAFETY: `umask` is async-signal-safe and the closure allocates nothing.
        unsafe {
            c.pre_exec(move || {
                libc::umask(mode);
                Ok(())
            });
        }
    }
    for (k, v) in vars {
        if *k != "DRIVER_UMASK" && *k != "DRIVER_CLOSED_STDOUT" {
            c.env(k, v);
        }
    }
    c.spawn().unwrap()
}

/// Block until `child` has `lock` open. The child's exit is the failure.
fn wait_until_lock_fd(child: &mut std::process::Child, lock: &Path) {
    let fds = format!("/proc/{}/fd", child.id());
    let exe = format!("/proc/{}/exe", child.id());
    let binary = std::fs::canonicalize(env!("CARGO_BIN_EXE_eb-pipeline")).unwrap();
    loop {
        // A forked child that has not yet exec'd the binary still holds the
        // descriptors of this process, the lock among them, and has no
        // signal handlers; only the exec'd binary counts.
        let exec_done = std::fs::read_link(&exe).is_ok_and(|path| path == binary);
        let opened = exec_done
            && std::fs::read_dir(&fds)
                .into_iter()
                .flatten()
                .flatten()
                .any(|entry| std::fs::read_link(entry.path()).is_ok_and(|path| path == lock));
        if opened {
            return;
        }
        assert!(
            child.try_wait().unwrap().is_none(),
            "the run ended before it opened {}",
            lock.display()
        );
        std::thread::yield_now();
    }
}

fn finish(env: &Env, child: std::process::Child) -> Out {
    let o = child.wait_with_output().unwrap();
    let result = std::fs::read_to_string(env.dir.path().join("result.json"))
        .ok()
        .map(|t| serde_json::from_str(&t).unwrap());
    Out {
        code: o.status.code().unwrap_or(-1),
        stdout: o.stdout,
        stderr: String::from_utf8_lossy(&o.stderr).into_owned(),
        result,
    }
}

fn go(env: &Env, list: &str, vars: &[(&str, &str)]) -> Out {
    let c = driver(env, list, vars, &[]);
    finish(env, c)
}

fn calls(env: &Env, name: &str) -> Vec<String> {
    std::fs::read_to_string(env.dir.path().join(name))
        .map(|t| t.lines().map(str::to_string).collect())
        .unwrap_or_default()
}

/// Install the module file the staged-rebuild check looks for.
fn install_module(env: &Env, rel: &str) {
    let p = env.dir.path().join("install/modules/all").join(rel);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, "-- module\n").unwrap();
}

const LIST: &str = "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\n";

#[test]
fn a_log_root_through_a_link_is_handed_on_by_its_physical_path() {
    // A log root under a link that resolves per node (a node-local /sw/arch
    // or /scratch-local link on a cluster) names another tree on the node a
    // phase runs on, so the run names the root by its physical path.
    let env = setup("");
    let root = env.dir.path();
    let real = root.join("real-logs");
    std::fs::create_dir(&real).unwrap();
    std::os::unix::fs::symlink(&real, root.join("logs")).unwrap();
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let physical = std::fs::canonicalize(&real).unwrap();
    let log_dir = o.result.unwrap()["log_dir"].as_str().unwrap().to_string();
    assert!(
        Path::new(&log_dir).starts_with(&physical),
        "{log_dir} is not under {}",
        physical.display()
    );
    assert!(
        o.stderr.contains("INFO [site] t: filesystems.log_root"),
        "{}",
        o.stderr
    );
}

/// `setup` with `[sources]` on and the source paths `src/{target}` and
/// `shared` under the test directory.
fn setup_sources() -> Env {
    let env = setup("[sources]\n");
    let root = env.dir.path();
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        &format!("log_root = \"{}/logs\"", root.display()),
        &format!(
            "log_root = \"{r}/logs\"\nsource_paths = [\"{r}/src/{{target}}\", \"{r}/shared\"]",
            r = root.display()
        ),
    );
    std::fs::write(&env.site, text).unwrap();
    env
}

/// The names under the staging directory of `src/cpu`.
fn staging_entries(env: &Env) -> Vec<String> {
    let mut names: Vec<String> =
        std::fs::read_dir(env.dir.path().join("src/cpu/.eb-pipeline-staging"))
            .map(|d| {
                d.flatten()
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .collect()
            })
            .unwrap_or_default();
    names.sort();
    names
}

#[test]
fn a_fetch_downloads_only_the_modules_the_probe_finds_missing() {
    // `eb --fetch --robot` takes no account of installed modules: it
    // downloaded the sources of every dependency, installed ones included,
    // and stopped at the EULA of a CUDA that was already there.
    let env = setup_sources();
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --accept-eula-for=X\n",
        &[("STUB_EB_MISSING", "Dep-3.0.eb")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let probes = calls(&env, "eb.probes");
    assert_eq!(
        probes,
        ["Foo-1.0-foss-2025a.eb --robot --accept-eula-for=X --missing-modules"],
        "{probes:?}"
    );
    let fetches: Vec<String> = calls(&env, "eb.calls")
        .into_iter()
        .filter(|c| c.contains(" --fetch"))
        .collect();
    assert_eq!(
        fetches,
        ["Dep-3.0.eb --fetch --accept-eula-for=X"],
        "{fetches:?}"
    );
}

#[test]
fn a_line_whose_closure_is_installed_fetches_nothing_unless_it_rebuilds() {
    let env = setup_sources();
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb --rebuild\n",
        &[("STUB_EB_MISSING", "none")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(
        o.stderr.contains(
            "Foo-1.0-foss-2025a: every module of its closure is installed; nothing to fetch"
        ),
        "{}",
        o.stderr
    );
    let fetches: Vec<String> = calls(&env, "eb.calls")
        .into_iter()
        .filter(|c| c.contains(" --fetch"))
        .collect();
    assert_eq!(fetches, ["Bar-2.0-foss-2025a.eb --fetch"], "{fetches:?}");
}

#[test]
fn a_fetch_downloads_into_staging_and_only_a_fetch_that_succeeds_moves_its_files() {
    // EasyBuild writes a download into the final name under the first source
    // path, so a fetch killed or failed there left a part of the file that
    // later fetches took for the source. Fetches download into a staging
    // directory, and only one that exits 0 moves what it downloaded.
    let env = setup_sources();
    let root = env.dir.path();
    let o = go(
        &env,
        LIST,
        &[
            ("STUB_EB_DOWNLOAD", "1"),
            ("STUB_EB_FAIL", "Foo-1.0-foss-2025a"),
        ],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    let bar = root.join("src/cpu/s/Bar-2.0-foss-2025a.tar.gz");
    assert_eq!(
        std::fs::read_to_string(&bar).unwrap(),
        "downloaded\n",
        "{}",
        o.stderr
    );
    assert!(
        !root.join("src/cpu/s/Foo-1.0-foss-2025a.tar.gz").exists(),
        "the download of a fetch that failed reached the source path"
    );
    let first = std::fs::read_to_string(root.join("fetch.first.Bar-2.0-foss-2025a")).unwrap();
    assert!(
        first
            .trim()
            .starts_with(&format!("{}/src/cpu/.eb-pipeline-staging/", root.display())),
        "{first}"
    );
    let env_file = std::fs::read_to_string(root.join("env.fetch.Bar-2.0-foss-2025a")).unwrap();
    assert!(
        env_file.contains(&format!(":{r}/src/cpu:{r}/shared\n", r = root.display())),
        "{env_file}"
    );
    assert!(
        staging_entries(&env).is_empty(),
        "{:?}",
        staging_entries(&env)
    );
}

#[test]
fn a_run_removes_the_staging_directories_no_live_run_holds() {
    // A run that is killed leaves its staging directory, where no fetch
    // looks; the next run removes it once its lock is free, and leaves the
    // one a live run holds.
    let env = setup_sources();
    let staging = env.dir.path().join("src/cpu/.eb-pipeline-staging");
    for name in ["dead-1", "live-2"] {
        std::fs::create_dir_all(staging.join(name).join("l/LibTIFF")).unwrap();
        std::fs::write(staging.join(name).join("l/LibTIFF/tiff.tar.gz"), "").unwrap();
        std::fs::write(staging.join(format!("{name}.lock")), "").unwrap();
    }
    let _live = hold_lock(&staging.join("live-2.lock"), true);
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(staging_entries(&env), vec!["live-2", "live-2.lock"]);
    assert!(
        o.stderr
            .contains("the staging directory of a run that ended without removing it"),
        "{}",
        o.stderr
    );
}

#[test]
fn success_exits_zero_and_records_lines() {
    let env = setup("");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["exit_code"], 0);
    assert_eq!(r["counts"]["success"], 2);
    assert_eq!(r["lines"].as_array().unwrap().len(), 2);
    assert!(r["not_configured"]
        .as_array()
        .unwrap()
        .iter()
        .any(|p| p == "admission"));
    assert!(calls(&env, "keeplogs.calls").is_empty());
    assert!(
        o.stderr
            .contains("INFO [build] cpu: Foo-1.0-foss-2025a: ok"),
        "{}",
        o.stderr
    );
}

#[test]
fn the_environment_table_refuses_or_drops_before_anything_starts() {
    let env = setup("[environment]\nrefuse = [\"EBP_TEST_INJECT\"]\ndrop = [\"EBP_TEST_DROP\"]\n");
    let o = go(&env, LIST, &[("EBP_TEST_INJECT", "1")]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(o.stderr.contains("EBP_TEST_INJECT is set"), "{}", o.stderr);
    assert!(o.result.is_none());
    assert!(calls(&env, "eb.calls").is_empty());

    let o = go(
        &env,
        LIST,
        &[("EBP_TEST_INJECT", ""), ("EBP_TEST_DROP", "x")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("dropping the inherited EBP_TEST_DROP (x)"),
        "{}",
        o.stderr
    );
}

#[test]
fn a_named_environment_is_all_the_commands_of_a_run_see() {
    let env = setup(
        "[environment]\nkeep = [\"PATH\", \"STUB_DIR\", \"SLURM_JOB_ID\"]\n\
         [environment.set]\nMODULEPATH = \"/site/modules\"\n",
    );
    let dump = env.dir.path().join("eb.env");
    write_exec(
        &env.stubs.join("eb"),
        &EB.replacen('\n', &format!("\nenv >> {}\n", dump.display()), 1),
    );
    let o = go(
        &env,
        LIST,
        &[("EBP_TEST_LEAK", "1"), ("MODULEPATH", "/inherited")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("environment named by the site file: 3 kept, 1 set"),
        "{}",
        o.stderr
    );
    let seen = std::fs::read_to_string(&dump).unwrap();
    let names: Vec<&str> = seen.lines().filter_map(|l| l.split('=').next()).collect();
    assert!(
        seen.lines().any(|l| l == "MODULEPATH=/site/modules"),
        "{seen}"
    );
    assert!(!seen.contains("/inherited"), "{seen}");
    assert!(!names.contains(&"EBP_TEST_LEAK"), "{seen}");
    assert!(names.contains(&"STUB_DIR"), "{seen}");
}

#[test]
fn a_kept_variable_the_site_also_refuses_is_invalid_input() {
    let env = setup("[environment]\nrefuse = [\"LD_PRELOAD\"]\nkeep = [\"LD_PRELOAD\"]\n");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 2, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("environment.keep: `LD_PRELOAD` is in environment.refuse"),
        "{}",
        o.stderr
    );
}

#[test]
fn the_summary_gets_one_row_per_line_of_the_result() {
    let env = setup("");
    let summary = env.dir.path().join("summary.log");
    std::fs::write(&summary, "earlier\n").unwrap();
    let c = driver(&env, LIST, &[], &["--summary", summary.to_str().unwrap()]);
    let o = finish(&env, c);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let text = std::fs::read_to_string(&summary).unwrap();
    let rows: Vec<&str> = text.lines().collect();
    assert_eq!(rows.len(), 3, "{text}");
    assert_eq!(rows[0], "earlier");
    for r in &rows[1..] {
        assert!(r.ends_with(" SUCCESS"), "{r}");
        assert_eq!(r.find(" SUCCESS"), Some(60), "{r}");
    }
}

/// Stub `sbatch`, `squeue` and `scancel` for an `[admission] anchor`, named
/// by path in `[scheduler]`: `sbatch` submits job 77, `squeue` reports it in
/// `state`, and each records its arguments in the file returned.
fn anchor_stubs(env: &Env, state: &str) -> PathBuf {
    let stubs = &env.stubs;
    let calls = env.dir.path().join("slurm.calls");
    for (n, body) in [
        (
            "sbatch",
            format!(
                "#!/bin/sh\necho \"sbatch $*\" >> {c}\ncat > {d}/anchor.script\necho \"77;cluster\"\n",
                c = calls.display(),
                d = env.dir.path().display()
            ),
        ),
        (
            "squeue",
            format!(
                "#!/bin/sh\necho \"squeue $*\" >> {c}\necho {state}\n",
                c = calls.display()
            ),
        ),
        (
            "scancel",
            format!("#!/bin/sh\necho \"scancel $*\" >> {c}\n", c = calls.display()),
        ),
    ] {
        let p = stubs.join(n);
        std::fs::write(&p, body).unwrap();
        std::fs::set_permissions(&p, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    }
    // The programs are named by path; none is looked up on PATH.
    let named = format!(
        "[scheduler]\nsbatch = \"{s}/sbatch\"\nsqueue = \"{s}/squeue\"\nscancel = \"{s}/scancel\"\n",
        s = stubs.display()
    );
    let site = std::fs::read_to_string(&env.site).unwrap();
    if !site.contains(&named) {
        std::fs::write(&env.site, site.replacen("[scheduler]\n", &named, 1)).unwrap();
    }
    calls
}

#[test]
fn a_run_refused_before_it_writes_a_result_appends_no_earlier_rows() {
    let env = setup("[environment]\nrefuse = [\"EBP_TEST_INJECT\"]\n");
    let summary = env.dir.path().join("summary.log");
    let s = summary.to_str().unwrap();
    let o = finish(&env, driver(&env, LIST, &[], &["--summary", s]));
    assert_eq!(o.code, 0, "{}", o.stderr);
    let first = std::fs::read_to_string(&summary).unwrap();
    assert_eq!(first.lines().count(), 2, "{first}");
    // The earlier run's result stays where the refused run would write its own.
    let o = finish(
        &env,
        driver(&env, LIST, &[("EBP_TEST_INJECT", "1")], &["--summary", s]),
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(o.result.is_some());
    assert_eq!(std::fs::read_to_string(&summary).unwrap(), first);
}

#[test]
fn a_failed_gate_refuses_the_run_with_78_before_anything_starts() {
    let env = setup("");
    let summary = env.dir.path().join("summary.log");
    for gate in ["--check-built-sources", "--check-licences"] {
        let o = finish(
            &env,
            driver(
                &env,
                LIST,
                &[],
                &[gate, "--summary", summary.to_str().unwrap()],
            ),
        );
        assert_eq!(o.code, 78, "{gate}: {}", o.stderr);
        assert!(
            o.stderr.contains("the run is refused"),
            "{gate}: {}",
            o.stderr
        );
        assert!(o.result.is_none(), "{gate}");
        assert!(calls(&env, "eb.calls").is_empty(), "{gate}");
    }
    assert!(!summary.exists());
}

#[test]
fn the_admission_anchor_is_held_for_the_run_and_cancelled_after() {
    let env = setup(&format!(
        "{ADMISSION}anchor = [\"-p\", \"short\", \"-t\", \"1:00:00\"]\n"
    ));
    let calls = anchor_stubs(&env, "RUNNING");
    let o = go(&env, LIST, &[]);
    let lines: Vec<String> = std::fs::read_to_string(&calls)
        .unwrap()
        .lines()
        .map(str::to_string)
        .collect();
    assert_eq!(
        lines.first().map(String::as_str),
        Some(
            "sbatch --parsable -p short -t 1:00:00 --job-name=r1-cpu-admission --output=/dev/null"
        ),
        "{}",
        o.stderr
    );
    assert_eq!(lines.last().map(String::as_str), Some("scancel 77"));
    assert_eq!(
        std::fs::read_to_string(env.dir.path().join("anchor.script")).unwrap(),
        format!(
            "#!{} anchor-hold\n",
            std::fs::canonicalize(env!("CARGO_BIN_EXE_eb-pipeline"))
                .unwrap()
                .display()
        )
    );
    assert!(o.stderr.contains("anchor job 77 holds"), "{}", o.stderr);
}

#[test]
fn an_anchor_job_that_ends_before_it_runs_refuses_the_run_and_is_cancelled() {
    let env = setup(&format!("{ADMISSION}anchor = [\"-p\", \"short\"]\n"));
    for (state, why) in [
        ("", "is gone, not running"),
        ("FAILED", "is FAILED, not running"),
    ] {
        let slurm = anchor_stubs(&env, state);
        let _ = std::fs::remove_file(&slurm);
        let o = go(&env, LIST, &[]);
        assert_eq!(o.code, 78, "{state}: {}", o.stderr);
        assert!(o.stderr.contains(why), "{state}: {}", o.stderr);
        assert_eq!(
            std::fs::read_to_string(&slurm).unwrap().lines().last(),
            Some("scancel 77"),
            "{state}"
        );
        assert!(
            calls(&env, "eb.calls").is_empty(),
            "{state}: a line was built"
        );
    }
}

#[test]
fn an_anchor_job_that_does_not_start_in_time_refuses_the_run_and_is_cancelled() {
    let env = setup(&format!(
        "{ADMISSION}anchor = [\"-p\", \"short\"]\nanchor_wait_seconds = 0\n"
    ));
    let slurm = anchor_stubs(&env, "PENDING");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(
        o.stderr.contains("job 77 did not start within 0 seconds"),
        "{}",
        o.stderr
    );
    let lines = std::fs::read_to_string(&slurm).unwrap();
    assert_eq!(lines.lines().last(), Some("scancel 77"), "{lines}");
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn a_signalled_run_cancels_its_anchor_job() {
    let env = setup(&format!("{ADMISSION}anchor = [\"-p\", \"short\"]\n"));
    let slurm = anchor_stubs(&env, "RUNNING");
    let ready = common::ReadyFifo::open(&env.dir.path().join("ready.fifo"));
    let mut child = driver(
        &env,
        LIST,
        &[("STUB_EB_SLEEP", "1"), ("STUB_READY_FIFO", ready.path())],
        &[],
    );
    ready.wait();
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    assert_eq!(child.wait().unwrap().code(), Some(143));
    let lines = std::fs::read_to_string(&slurm).unwrap();
    assert_eq!(lines.lines().last(), Some("scancel 77"), "{lines}");
}

#[test]
fn successful_run_default_output_bytes_remain_unchanged() {
    let env = setup("");
    let o = go(&env, "Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 0);
    assert_eq!(o.stdout, b"");
    let root = env.dir.path().display();
    let stderr = format!(
        concat!(
            "INFO [licences] cpu: not configured\n",
            "INFO [shard] cpu: not configured\n",
            "INFO [sources] cpu: not configured\n",
            "INFO [admission] cpu: not configured\n",
            "INFO [checks] cpu: not configured\n",
            "INFO [caches] cpu: not configured\n",
            "INFO [logs] cpu: not configured\n",
            "INFO [build] cpu: Foo-1.0-foss-2025a: start\n",
            "INFO [build] cpu: Foo-1.0-foss-2025a: ok\n",
            "INFO [summary] cpu: summary.json and summary.html written in ",
            "{root}/logs/20260101_000000\n",
        ),
        root = root,
    );
    assert_eq!(o.stderr.as_bytes(), stderr.as_bytes());
}

#[test]
fn metrics_file_is_opt_in_and_atomically_replaced_after_a_run() {
    let env = setup("");
    let metrics = env.dir.path().join("pipeline.prom");
    assert!(!metrics.exists());

    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(!metrics.exists());

    std::fs::write(&metrics, "stale\n").unwrap();
    std::fs::set_permissions(&metrics, std::fs::Permissions::from_mode(0o644)).unwrap();
    let metrics_arg = metrics.to_str().unwrap();
    let child = driver(
        &env,
        LIST,
        &[("DRIVER_UMASK", "077")],
        &["--metrics-file", metrics_arg],
    );
    let o = finish(&env, child);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let text = std::fs::read_to_string(&metrics).unwrap();
    assert!(text.contains("eb_pipeline_last_run_result{"), "{text}");
    assert!(text.contains("eb_pipeline_items_built{"), "{text}");
    assert!(text.contains("} 2\n"), "{text}");
    assert!(!text.contains("stale"), "{text}");
    assert_eq!(
        std::fs::metadata(&metrics).unwrap().permissions().mode() & 0o777,
        0o644
    );
    assert!(
        !std::fs::read_dir(env.dir.path()).unwrap().any(|entry| entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .ends_with(".tmp"))
    );
}

#[test]
fn a_result_write_failure_does_not_leave_requested_metrics_stale() {
    let env = setup("");
    std::fs::create_dir(env.dir.path().join("result.json")).unwrap();
    let metrics = env.dir.path().join("pipeline.prom");
    std::fs::write(&metrics, "stale\n").unwrap();
    let metrics_arg = metrics.to_str().unwrap();

    let child = driver(&env, LIST, &[], &["--metrics-file", metrics_arg]);
    let o = finish(&env, child);

    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(o.stderr.contains("cannot write"), "{}", o.stderr);
    assert!(o.stderr.contains("result.json"), "{}", o.stderr);
    let text = std::fs::read_to_string(metrics).unwrap();
    assert!(text.contains("eb_pipeline_last_run_result{"), "{text}");
    assert!(!text.contains("stale"), "{text}");
}

#[test]
fn failures_of_both_requested_outputs_are_reported_in_option_order() {
    let env = setup("");
    std::fs::create_dir(env.dir.path().join("result.json")).unwrap();
    let metrics = env.dir.path().join("pipeline.prom");
    std::fs::create_dir(&metrics).unwrap();
    let metrics_arg = metrics.to_str().unwrap();

    let child = driver(&env, LIST, &[], &["--metrics-file", metrics_arg]);
    let o = finish(&env, child);

    assert_eq!(o.code, 1, "{}", o.stderr);
    let result_at = o.stderr.find("result.json").unwrap();
    let metrics_at = o.stderr.find("cannot write metrics").unwrap();
    assert!(result_at < metrics_at, "{}", o.stderr);
}

fn output_alias(original: &Path, kind: &str) -> PathBuf {
    match kind {
        "lexical" => original.to_path_buf(),
        "canonical" => {
            let alias = original.with_extension("symlink");
            std::os::unix::fs::symlink(original, &alias).unwrap();
            alias
        }
        "hard-link" => {
            let alias = original.with_extension("hardlink");
            std::fs::hard_link(original, &alias).unwrap();
            alias
        }
        _ => unreachable!(),
    }
}

fn assert_metrics_alias_refused(
    env: &Env,
    metrics: &Path,
    resume: Option<&Path>,
    json_option: &str,
) {
    let mut extra = vec!["--metrics-file", metrics.to_str().unwrap()];
    if let Some(resume) = resume {
        extra.extend(["--resume-result", resume.to_str().unwrap()]);
    }
    let child = driver(env, LIST, &[], &extra);
    let o = child.wait_with_output().unwrap();

    assert_eq!(o.status.code(), Some(2), "{:?}", o.status);
    let stderr = String::from_utf8(o.stderr).unwrap();
    assert!(
        stderr.contains(&format!(
            "{json_option} and --metrics-file must name different files"
        )),
        "{stderr}"
    );
    assert!(calls(env, "eb.calls").is_empty());
}

#[test]
fn metrics_cannot_alias_result_lexically_canonically_or_by_hard_link() {
    for kind in ["lexical", "canonical", "hard-link"] {
        let env = setup("");
        let result = env.dir.path().join("result.json");
        std::fs::write(&result, "keep result\n").unwrap();
        let metrics = output_alias(&result, kind);

        assert_metrics_alias_refused(&env, &metrics, None, "--result");

        assert_eq!(
            std::fs::read_to_string(&result).unwrap(),
            "keep result\n",
            "{kind}"
        );
    }
}

#[test]
fn metrics_cannot_alias_resume_result_lexically_canonically_or_by_hard_link() {
    for kind in ["lexical", "canonical", "hard-link"] {
        let env = setup("");
        let resume = env.dir.path().join("prior.json");
        std::fs::write(&resume, "keep prior\n").unwrap();
        let metrics = output_alias(&resume, kind);

        assert_metrics_alias_refused(&env, &metrics, Some(&resume), "--resume-result");

        assert_eq!(
            std::fs::read_to_string(&resume).unwrap(),
            "keep prior\n",
            "{kind}"
        );
        assert!(!env.dir.path().join("result.json").exists(), "{kind}");
    }
}

#[test]
fn metrics_cannot_share_one_file_with_both_json_roles() {
    let env = setup("");
    let shared = env.dir.path().join("result.json");
    std::fs::write(&shared, "keep shared\n").unwrap();

    assert_metrics_alias_refused(&env, &shared, Some(&shared), "--result");

    assert_eq!(std::fs::read_to_string(&shared).unwrap(), "keep shared\n");
}

#[test]
fn plan_out_cannot_alias_the_result_lexically_canonically_or_by_hard_link() {
    for kind in ["lexical", "canonical", "hard-link"] {
        let env = setup("");
        let result = env.dir.path().join("result.json");
        std::fs::write(&result, "keep result\n").unwrap();
        let plan = output_alias(&result, kind);
        let o = driver(&env, LIST, &[], &["--plan-out", plan.to_str().unwrap()])
            .wait_with_output()
            .unwrap();
        assert_eq!(o.status.code(), Some(2), "{kind}");
        let stderr = String::from_utf8(o.stderr).unwrap();
        assert!(
            stderr.contains("--result and --plan-out must name different files"),
            "{stderr}"
        );
        assert_eq!(
            std::fs::read_to_string(&result).unwrap(),
            "keep result\n",
            "{kind}"
        );
        assert!(calls(&env, "eb.calls").is_empty());
    }
}

#[test]
fn result_phases_follow_the_pipeline_order() {
    let env = setup("");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    let names: Vec<&str> = r["phases"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["name"].as_str().unwrap())
        .collect();
    let in_order: Vec<&str> = eb_pipeline::plan::PHASES
        .into_iter()
        .filter(|n| names.contains(n))
        .collect();
    assert_eq!(names, in_order);
    assert_eq!(names.first(), Some(&"preflight"), "{names:?}");
    assert!(!r["not_configured"].as_array().unwrap().is_empty());
}

#[test]
fn the_result_records_how_long_each_line_phase_and_run_took() {
    let env = setup("");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    let build = result_phase(&r, "build")["duration_seconds"]
        .as_f64()
        .unwrap();
    assert!(build.is_finite(), "{r}");
    for line in r["lines"].as_array().unwrap() {
        let took = line["duration_seconds"].as_f64().unwrap();
        assert!(took.is_finite() && took <= build, "{line}");
    }
    assert!(
        result_phase(&r, "preflight")
            .get("duration_seconds")
            .is_none(),
        "a phase that ran no command has no duration: {r}"
    );
    let run = r["duration_seconds"].as_f64().unwrap();
    assert!(run.is_finite() && build <= run, "{r}");
}

#[test]
fn a_leading_dash_easystack_entry_uses_its_robot_path() {
    let env = setup("[sources]\n");
    let root = env.dir.path().join("robot");
    std::fs::create_dir(&root).unwrap();
    std::fs::write(root.join("-Robot-1.0.eb"), "# robot-only easyconfig\n").unwrap();
    write_exec(
        &env.stubs.join("eb"),
        r#"#!/bin/sh
D="${STUB_DIR:?}"
operand=
robot=
separator=
for arg
do
  if [ -n "$separator" ]; then
    [ -z "$operand" ] || exit 91
    operand=$arg
  else
    case "$arg" in
      --) separator=1;;
      --robot=*) robot=${arg#--robot=};;
      --robot-paths=*) robot=${arg#--robot-paths=}; robot=${robot%%:*};;
    esac
  fi
done
[ "$operand" = "-Robot-1.0.eb" ] || exit 92
[ -n "$robot" ] && [ -f "$robot/$operand" ] || exit 93
[ ! -e "$operand" ] || exit 94
printf '%s\n' "$*" >> "$D/eb.calls"
case " $* " in *" --missing-modules "*) echo " * Robot/1.0 ($operand)";; esac
"#,
    );
    let easystack = format!(
        "easyconfigs:\n  - '-Robot-1.0.eb':\n      options:\n        robot: '{}'\n",
        root.display()
    );
    let plan_path = env.dir.path().join("plan.json");
    let child = driver_named(
        &env,
        "edge.yml",
        &easystack,
        &[],
        &["--plan-out", plan_path.to_str().unwrap()],
    );
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let called = calls(&env, "eb.calls");
    assert_eq!(called.len(), 3, "{called:?}");
    assert_eq!(
        called[0],
        format!(
            "--robot --robot={} --missing-modules -- -Robot-1.0.eb",
            root.display()
        )
    );
    assert_eq!(
        called[1],
        format!("--fetch --robot-paths={}: -- -Robot-1.0.eb", root.display())
    );
    assert!(
        called[2].starts_with(&format!("--robot={} --tmp-logdir=", root.display())),
        "{called:?}"
    );
    assert!(called[2].ends_with(" -- -Robot-1.0.eb"), "{called:?}");

    let result: Value =
        serde_json::from_slice(&std::fs::read(env.dir.path().join("result.json")).unwrap())
            .unwrap();
    assert_eq!(result["lines"][0]["easyconfig"], "-Robot-1.0.eb");
    let plan: Value = serde_json::from_slice(&std::fs::read(plan_path).unwrap()).unwrap();
    assert_eq!(
        plan["phases"]
            .as_array()
            .unwrap()
            .iter()
            .find(|phase| phase["name"] == "build")
            .unwrap()["commands"][0]["argv"]
            .as_array()
            .unwrap()
            .last()
            .unwrap(),
        "-Robot-1.0.eb"
    );
}

#[test]
fn easystack_special_names_stay_single_plan_arguments() {
    let env = setup("");
    let root = env.dir.path();
    let plan_path = root.join("plan with λ.json");
    let child = driver_named(
        &env,
        "stack with λ.yml",
        "easyconfigs:\n  - space name.eb\n  - λ-name.eb\n",
        &[],
        &["--dry-run", "--plan-out", plan_path.to_str().unwrap()],
    );
    let output = child.wait_with_output().unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        output.stderr,
        b"INFO [run] cpu: dry run: nothing executed\n"
    );
    let bytes = std::fs::read(&plan_path).unwrap();
    assert!(bytes.windows("λ".len()).any(|part| part == "λ".as_bytes()));
    let plan: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(
        plan["list"],
        root.join("stack with λ.yml").display().to_string()
    );
    let commands = plan["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|phase| phase["name"] == "build")
        .unwrap()["commands"]
        .as_array()
        .unwrap();
    let operands: Vec<&str> = commands
        .iter()
        .filter(|command| {
            command["name"]
                .as_str()
                .is_some_and(|name| name.starts_with("build:"))
        })
        .map(|command| command["argv"][1].as_str().unwrap())
        .collect();
    assert_eq!(operands, ["space name.eb", "λ-name.eb"]);
    let stdout = output.stdout;
    assert!(stdout
        .windows(b"eb 'space name.eb'".len())
        .any(|part| part == b"eb 'space name.eb'"));
    assert!(stdout
        .windows("eb 'λ-name.eb'".len())
        .any(|part| part == "eb 'λ-name.eb'".as_bytes()));
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn one_failed_line_exits_one_never_a_sum() {
    let env = setup("");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\nBar-2.0-foss-2025a.eb\nBaz-3.0-foss-2025a.eb\n",
        &[("STUB_EB_FAIL", "Foo-1.0-foss-2025a,Baz-3.0-foss-2025a")],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["counts"]["failed"], 2);
    assert_eq!(r["counts"]["success"], 1);
    let k = calls(&env, "keeplogs.calls");
    assert_eq!(k.len(), 2);
    assert!(k[0].starts_with("failed 1 Foo-1.0-foss-2025a "), "{k:?}");
}

/// Replace the site's `[modules]` table: `lmod_cmd` is a stub that runs
/// `checks`, then [`LMOD_STUB`]; `init` is `modules`.
fn with_modules(env: &Env, checks: &str, modules: &[&str]) {
    let path = env.dir.path().join("lmod");
    write_exec(&path, &format!("#!/bin/sh\n{checks}\n{LMOD_STUB}"));
    let list: Vec<String> = modules.iter().map(|m| format!("{m:?}")).collect();
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "[modules]\ninit = []",
        &format!(
            "[modules]\nlmod_cmd = {:?}\ninit = [{}]",
            path.display().to_string(),
            list.join(", ")
        ),
    );
    std::fs::write(&env.site, text).unwrap();
}

/// Lmod's JSON interface for the stub: `lmod json CMD ARGS...` records
/// `CMD ARGS...`, and `Missing/1.0` does not load.
const LMOD_STUB: &str = r#"shift
echo "$*" >> "$STUB_DIR/module.calls"
if [ "$*" = "load Missing/1.0" ]; then echo '{"_mlstatus":false}'; exit 1; fi
echo '{"alias":{},"shellFunc":{},"env":{},"unset":{},"_mlstatus":true}'
"#;

#[test]
fn the_module_wrapper_purges_then_loads_each_init_module_in_order() {
    let env = setup("");
    with_modules(
        &env,
        "",
        &["EESSI/2026.06", "EESSI-extend/2026.06-easybuild"],
    );
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 2);
    assert_eq!(
        calls(&env, "module.calls")[..3],
        [
            "purge",
            "load EESSI/2026.06",
            "load EESSI-extend/2026.06-easybuild"
        ]
    );
}

#[test]
fn eessi_commands_do_not_inherit_another_install_mode_or_cpu_override() {
    let env = setup("\n[modules.eessi]\nsite_install = true\n");
    let init = r#"
[ -z "${EESSI_CVMFS_INSTALL+x}" ] || exit 17
[ -z "${EESSI_SOFTWARE_SUBDIR_OVERRIDE+x}" ] || exit 18
[ "${EESSI_SITE_INSTALL:-}" = 1 ] || exit 19"#;
    with_modules(
        &env,
        init,
        &["EESSI/2026.06", "EESSI-extend/2026.06-easybuild"],
    );

    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\n",
        &[
            ("EESSI_CVMFS_INSTALL", "1"),
            ("EESSI_SOFTWARE_SUBDIR_OVERRIDE", "x86_64/amd/zen4"),
        ],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 1);
}

#[test]
fn eessi_commands_do_not_inherit_default_or_custom_target_overrides() {
    let env = setup(
        "\n[modules.eessi]\nsite_install = true\ncpu_override_var = \"SITE_CPU_OVERRIDE\"\naccel_override_var = \"SITE_ACCEL_OVERRIDE\"\n",
    );
    let init = r#"
[ -z "${EESSI_SOFTWARE_SUBDIR_OVERRIDE+x}" ] || exit 17
[ -z "${EESSI_ACCELERATOR_TARGET_OVERRIDE+x}" ] || exit 18
[ -z "${SITE_CPU_OVERRIDE+x}" ] || exit 19
[ -z "${SITE_ACCEL_OVERRIDE+x}" ] || exit 20"#;
    with_modules(&env, init, &["EESSI/2026.06"]);

    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\n",
        &[
            ("EESSI_SOFTWARE_SUBDIR_OVERRIDE", "x86_64/amd/zen4"),
            ("EESSI_ACCELERATOR_TARGET_OVERRIDE", "accel/nvidia/cc90"),
            ("SITE_CPU_OVERRIDE", "x86_64/amd/zen4"),
            ("SITE_ACCEL_OVERRIDE", "accel/nvidia/cc90"),
        ],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 1);
}

#[test]
fn the_module_wrapper_uses_the_bootstrap_modulepath_before_the_init_modules() {
    let env = setup("\n[modules.eessi]\nbootstrap_modulepath = \"/sw/noarch/modulefiles/all\"\n");
    with_modules(&env, "", &["EESSI/2026.06", "EasyBuild/5.4.2"]);
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        calls(&env, "module.calls")[..4],
        [
            "purge",
            "use /sw/noarch/modulefiles/all",
            "load EESSI/2026.06",
            "load EasyBuild/5.4.2"
        ]
    );
}

#[test]
fn a_module_that_does_not_load_fails_the_line() {
    let env = setup("");
    with_modules(&env, "", &["Missing/1.0"]);
    let o = go(&env, "Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
    assert_eq!(o.result.unwrap()["counts"]["failed"], 1);
    assert_eq!(
        calls(&env, "module.calls"),
        ["purge", "load Missing/1.0", "purge", "load Missing/1.0"],
        "the build and keep-failed steps each stop at the module"
    );
}

const ADMISSION: &str = r#"
[admission]
quota_json = "/opt/q.json"
reservations = "/scratch/res"
default_footprint = 500
attempts = 3
wait_seconds = 0
max_wait_seconds = 0
"#;

#[test]
fn admission_refused_after_n_attempts_exits_78() {
    let env = setup(ADMISSION);
    let o = go(&env, LIST, &[("STUB_ADMIT_OK_AT", "0")]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(
        o.stderr.contains("admission refused after 3 attempts"),
        "{}",
        o.stderr
    );
    assert!(
        o.stderr.contains(r#"{"admitted":false,"attempt":3}"#),
        "{}",
        o.stderr
    );
    assert!(
        calls(&env, "eb.calls").is_empty(),
        "no build step may start"
    );
    let r = o.result.unwrap();
    assert_eq!(r["admission"][0]["attempts"], 3);
    assert_eq!(r["admission"][0]["outcome"], "refused");
    assert_eq!(r["counts"]["skipped"], 2);
}

#[test]
fn admission_retries_keep_the_last_valid_json_report() {
    let env = setup(ADMISSION);
    let o = go(
        &env,
        LIST,
        &[
            ("STUB_ADMIT_OK_AT", "0"),
            ("STUB_ADMIT_TRAILER", "{not json}"),
        ],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    let admission = &o.result.unwrap()["admission"][0];
    assert_eq!(admission["attempts"], 3);
    assert_eq!(admission["last_json"], r#"{"admitted":false,"attempt":3}"#);
}

#[test]
fn admission_admitted_on_second_attempt() {
    let env = setup(ADMISSION);
    let o = go(&env, LIST, &[("STUB_ADMIT_OK_AT", "2")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["admission"][0]["attempts"], 2);
    assert_eq!(r["admission"][0]["outcome"], "admitted");
    assert_eq!(calls(&env, "eb.calls").len(), 2);
}

#[test]
fn an_admission_step_that_never_started_is_retried() {
    let env = setup(ADMISSION);
    let o = go(
        &env,
        LIST,
        &[
            ("STUB_ADMIT_FAIL_EXIT", "1"),
            ("STUB_ADMIT_FAIL_UNTIL", "1"),
        ],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("the admission step did not start (exit 1) on attempt 1 of 3"),
        "{}",
        o.stderr
    );
    let r = o.result.unwrap();
    assert_eq!(r["admission"][0]["attempts"], 2);
    assert_eq!(r["admission"][0]["outcome"], "admitted");
    assert_eq!(calls(&env, "eb.calls").len(), 2);
}

#[test]
fn an_admission_step_that_never_starts_fails_after_the_last_attempt() {
    let env = setup(ADMISSION);
    let o = go(&env, LIST, &[("STUB_ADMIT_FAIL_EXIT", "1")]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("admission failed: the admission step never started (exit 1) in 3 attempts"),
        "{}",
        o.stderr
    );
    assert_eq!(calls(&env, "admit.count"), ["3"]);
    assert!(
        calls(&env, "eb.calls").is_empty(),
        "no build step may start"
    );
    let r = o.result.unwrap();
    assert_eq!(r["admission"][0]["attempts"], 3);
    assert_eq!(r["admission"][0]["outcome"], "failed");
    assert!(r["admission"][0].get("last_json").is_none());
    assert_eq!(result_phase(&r, "admission")["status"], "failed");
}

#[test]
fn a_failed_stack_admit_that_reported_json_ends_the_run_at_once() {
    let env = setup(ADMISSION);
    let o = go(
        &env,
        LIST,
        &[
            ("STUB_ADMIT_FAIL_EXIT", "1"),
            (
                "STUB_ADMIT_FAIL_JSON",
                r#"{"error":"quota source unreadable"}"#,
            ),
        ],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(
        o.stderr.contains("admission failed: stack admit exited 1"),
        "{}",
        o.stderr
    );
    assert_eq!(calls(&env, "admit.count"), ["1"]);
    let r = o.result.unwrap();
    assert_eq!(r["admission"][0]["attempts"], 1);
    assert_eq!(r["admission"][0]["outcome"], "failed");
    assert_eq!(
        r["admission"][0]["last_json"],
        r#"{"error":"quota source unreadable"}"#
    );
}

#[test]
fn a_stack_admit_usage_error_ends_the_run_with_usage() {
    let env = setup(ADMISSION);
    let o = go(&env, LIST, &[("STUB_ADMIT_FAIL_EXIT", "2")]);
    assert_eq!(o.code, 2, "{}", o.stderr);
    assert!(
        o.stderr.contains("admission failed: stack admit exited 2"),
        "{}",
        o.stderr
    );
    assert_eq!(calls(&env, "admit.count"), ["1"]);
    let r = o.result.unwrap();
    assert_eq!(r["admission"][0]["attempts"], 1);
    assert_eq!(r["admission"][0]["outcome"], "failed");
}

/// Put the reservations and the admission lock under the test directory;
/// returns the reservation file of the job the driver runs as.
fn reservations_here(env: &Env, lock_kind: &str) -> PathBuf {
    let root = env.dir.path();
    let res = root.join("res");
    std::fs::create_dir(&res).unwrap();
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "reservations = \"/scratch/res\"",
        &format!(
            "reservations = \"{}\"\nlock = \"{}\"\nlock_kind = \"{lock_kind}\"",
            res.display(),
            root.join("admission.lock").display()
        ),
    );
    std::fs::write(&env.site, text).unwrap();
    res.join("12345.json")
}

fn result_phase<'a>(r: &'a Value, name: &str) -> &'a Value {
    r["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == name)
        .unwrap()
}

#[test]
fn each_unit_releases_its_reservation_when_it_ends() {
    let env = setup(&format!(
        "[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n{ADMISSION}"
    ));
    let held = reservations_here(&env, "flock");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "admit.saw"), ["free", "free"]);
    assert!(!held.exists(), "{}", o.stderr);
    assert!(
        o.stderr.contains("INFO [admission] cpu: released"),
        "{}",
        o.stderr
    );
}

#[test]
fn a_reservation_another_writer_rewrote_is_kept() {
    for (phase, kept) in [("forecast", true), ("waiting", true), ("admitted", false)] {
        let env = setup(ADMISSION);
        let held = reservations_here(&env, "flock");
        let o = go(&env, LIST, &[("STUB_ADMIT_PHASE", phase)]);
        assert_eq!(o.code, 0, "{phase}: {}", o.stderr);
        assert_eq!(held.exists(), kept, "{phase}: {}", o.stderr);
        assert_eq!(
            o.stderr
                .contains("no longer this job's admitted reservation"),
            kept,
            "{phase}: {}",
            o.stderr
        );
    }
}

#[test]
fn the_release_waits_for_the_admission_lock() {
    for kind in ["flock", "posix"] {
        let env = setup(ADMISSION);
        let held = reservations_here(&env, kind);
        let lock = hold_lock(&env.dir.path().join("admission.lock"), kind == "posix");
        let ready = common::ReadyFifo::open(&env.dir.path().join(format!("admit-{kind}.fifo")));
        let mut child = driver(&env, LIST, &[("STUB_READY_FIFO", ready.path())], &[]);
        ready.wait();
        assert!(
            child.try_wait().unwrap().is_none(),
            "{kind}: the run ended while the lock was held"
        );
        assert!(held.exists(), "{kind}");
        drop(lock);
        let o = finish(&env, child);
        assert_eq!(o.code, 0, "{kind}: {}", o.stderr);
        assert!(!held.exists(), "{kind}: {}", o.stderr);
    }
}

#[test]
fn build_phase_is_skipped_when_admission_refuses_before_any_line() {
    let env = setup(ADMISSION);
    let o = go(&env, LIST, &[("STUB_ADMIT_OK_AT", "0")]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(result_phase(&r, "admission")["status"], "refused");
    let b = result_phase(&r, "build");
    assert_eq!(b["status"], "skipped", "{b}");
    assert!(
        b["note"].as_str().unwrap().contains("admission refused"),
        "{b}"
    );
}

#[test]
fn build_phase_is_refused_when_every_line_that_ran_was_refused() {
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\n",
        &[("STUB_STAGED_CODE", "2")],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(result_phase(&r, "build")["status"], "refused");
}

#[test]
fn admission_required_without_config_refuses() {
    let env = setup("[admission]\nrequired = true\ndefault_footprint = 500\n");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn staged_rebuild_refusal_is_translated() {
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\n",
        &[("STUB_STAGED_CODE", "2")],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    let r = o.result.unwrap();
    let l = &r["lines"][0];
    assert_eq!(l["status"], "refused");
    assert_eq!(l["translated_from"], 2);
    assert!(l["note"].as_str().unwrap().contains("refusal"));
    assert_eq!(calls(&env, "staged.calls").len(), 1);
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn a_held_state_root_lock_refuses_the_line_when_lock_timeout_runs_out() {
    let env = setup("[rebuild]\nstaged = true\nlock_timeout = 1\n");
    let r = env.dir.path().display().to_string();
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "staged = true",
        &format!("staged = true\nstate_root = \"{r}/state\""),
    );
    std::fs::write(&env.site, text).unwrap();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    std::fs::create_dir(env.dir.path().join("state")).unwrap();
    let _held = hold_lock(&env.dir.path().join("state/.lock"), false);
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\n",
        &[("STUB_STAGED_LOCKS", "1")],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    let c = calls(&env, "staged.calls");
    assert!(
        c[0].contains(&format!(" --state-root {r}/state --lock-timeout 1 ")),
        "{c:?}"
    );
    let why = format!(
        "another eb-staged-rebuild holds the lock at {r}/state/.lock, and rebuild.lock_timeout (1 s) ran out"
    );
    let l = &o.result.unwrap()["lines"][0];
    assert_eq!(l["status"], "refused");
    assert_eq!(l["exit_code"], 78);
    assert_eq!(l["translated_from"], 2);
    assert_eq!(
        l["note"],
        format!("eb-staged-rebuild exit 2: {why}; translated to refused (78)")
    );
    assert!(
        o.stderr.contains(&format!(
            "cpu: Foo-1.0-foss-2025a: refused (exit 2): {why}\n"
        )),
        "{}",
        o.stderr
    );
}

#[test]
fn lock_timeout_zero_refuses_at_once_at_the_tool_default_state_root() {
    let env = setup("[rebuild]\nstaged = true\nlock_timeout = 0\n");
    let r = env.dir.path().display().to_string();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    // eb-staged-rebuild's default: EB_STAGED_REBUILD_STATE_ROOT, else
    // `.eb-staged-rebuild` next to the software tree.
    let from_env = format!("{r}/env-state");
    for (root, vars) in [
        (format!("{r}/install/.eb-staged-rebuild"), vec![]),
        (
            from_env.clone(),
            vec![("EB_STAGED_REBUILD_STATE_ROOT", from_env.as_str())],
        ),
    ] {
        std::fs::create_dir_all(&root).unwrap();
        let _held = hold_lock(&Path::new(&root).join(".lock"), false);
        let _ = std::fs::remove_file(env.dir.path().join("staged.calls"));
        let mut vars = vars;
        vars.push(("STUB_STAGED_LOCKS", "1"));
        let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &vars);
        assert_eq!(o.code, 78, "{root}: {}", o.stderr);
        assert!(calls(&env, "staged.calls")[0].contains(" --lock-timeout 0 "));
        assert_eq!(
            o.result.unwrap()["lines"][0]["note"],
            format!(
                "eb-staged-rebuild exit 2: another eb-staged-rebuild holds the lock at {root}/.lock, and rebuild.lock_timeout (0 s) ran out; translated to refused (78)"
            )
        );
    }
}

#[test]
fn a_held_lock_other_than_the_state_roots_is_named_alone() {
    let env = setup("[rebuild]\nstaged = true\n");
    let r = env.dir.path().display().to_string();
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "staged = true",
        &format!("staged = true\nstate_root = \"{r}/state\""),
    );
    std::fs::write(&env.site, text).unwrap();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    std::fs::create_dir(env.dir.path().join("ledger")).unwrap();
    let ledger = format!("{r}/ledger/.lock");
    let _held = hold_lock(Path::new(&ledger), false);
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\n",
        &[("STUB_STAGED_LOCKS", "1"), ("STUB_STAGED_LOCK", &ledger)],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(calls(&env, "staged.calls")[0]
        .contains(&format!(" --state-root {r}/state --lock-timeout 600 ")));
    assert_eq!(
        o.result.unwrap()["lines"][0]["note"],
        format!(
            "eb-staged-rebuild exit 2: another eb-staged-rebuild holds the lock at {ledger}; translated to refused (78)"
        )
    );
}

/// Without `rebuild.state_root`, a module that the line loads can set
/// EB_STAGED_REBUILD_STATE_ROOT in the line's shell, where eb-pipeline does
/// not see it.
#[test]
fn a_held_lock_at_a_state_root_a_module_sets_names_lock_timeout() {
    let env = setup("[rebuild]\nstaged = true\nlock_timeout = 0\n");
    let r = env.dir.path().display().to_string();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let root = format!("{r}/module-state");
    // Lmod's JSON for `load StateRoot/1.0` sets the state root.
    let init = format!(
        "if [ \"$2 $3\" = \"load StateRoot/1.0\" ]; then\n    \
         echo \"load StateRoot/1.0\" >> \"$STUB_DIR/module.calls\"\n    \
         echo '{{\"env\":{{\"EB_STAGED_REBUILD_STATE_ROOT\":\"{root}\"}},\"unset\":{{}},\"_mlstatus\":true}}'\n    \
         exit 0\nfi"
    );
    with_modules(&env, &init, &["StateRoot/1.0"]);
    std::fs::create_dir(&root).unwrap();
    let lock = format!("{root}/.lock");
    let _held = hold_lock(Path::new(&lock), false);
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\n",
        &[("STUB_STAGED_LOCKS", "1")],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(calls(&env, "module.calls").contains(&"load StateRoot/1.0".to_string()));
    let c = calls(&env, "staged.calls");
    assert!(
        !c[0].contains("--state-root") && c[0].contains(" --lock-timeout 0 "),
        "{c:?}"
    );
    let why = format!(
        "another eb-staged-rebuild holds the lock at {lock}, and rebuild.lock_timeout (0 s) ran out if that is the state root's lock: rebuild.state_root is unset, and eb-pipeline cannot see a state root that a module sets in EB_STAGED_REBUILD_STATE_ROOT"
    );
    let l = &o.result.unwrap()["lines"][0];
    assert_eq!(l["status"], "refused");
    assert_eq!(
        l["note"],
        format!("eb-staged-rebuild exit 2: {why}; translated to refused (78)")
    );
    assert!(
        o.stderr.contains(&format!(
            "cpu: Foo-1.0-foss-2025a: refused (exit 2): {why}\n"
        )),
        "{}",
        o.stderr
    );
}

#[test]
fn each_staged_line_passes_its_own_run_id() {
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    install_module(&env, "Bar/2.0-foss-2025a.lua");
    let list = "Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb -f\nFoo-1.0-foss-2025a.eb --force\n";
    let o = go(&env, list, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(o.result.unwrap()["counts"]["success"], 3);
    let id = |s: &str| {
        use sha2::{Digest, Sha256};
        let d = Sha256::digest(format!("r1-{s}").as_bytes());
        format!(
            "ebp-{}",
            d.iter()
                .take(8)
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        )
    };
    assert_eq!(
        calls(&env, "staged.runs"),
        [
            id("Foo-1.0-foss-2025a"),
            id("Bar-2.0-foss-2025a"),
            id("Foo-1.0-foss-2025a.2")
        ]
    );
    assert!(calls(&env, "eb.calls").is_empty());

    let again = go(&env, list, &[]);
    assert_eq!(again.code, 78, "{}", again.stderr);
    let r = again.result.unwrap();
    assert_eq!(r["counts"]["refused"], 3);
    assert_eq!(r["lines"][0]["translated_from"], 2);
}

#[test]
fn rebuild_line_without_installed_module_warns_and_runs_plain_eb() {
    let env = setup("[rebuild]\nstaged = true\n");
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let warn = format!(
        "WARN [build] cpu: Foo-1.0-foss-2025a: no module file {}/install/modules/all/Foo/1.0-foss-2025a[.lua] on the node that built it; the rebuild ran as plain eb",
        env.dir.path().display()
    );
    assert!(o.stderr.contains(&warn), "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 1);
    assert!(calls(&env, "staged.calls").is_empty());

    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(!o.stderr.contains("no module file"), "{}", o.stderr);
    assert_eq!(calls(&env, "staged.calls").len(), 1);
}

#[test]
fn staged_rebuild_failure_is_a_failure() {
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\n",
        &[("STUB_STAGED_CODE", "1")],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
}

#[test]
fn unsharded_plan_builds_the_list_and_exits_zero() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let o = go(&env, LIST, &[("STUB_SHARD", "unsharded")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["sharded"], false);
    let shard = r["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == "shard")
        .unwrap();
    assert_eq!(shard["status"], "unsharded");
    assert_eq!(calls(&env, "eb.calls").len(), 2);
}

#[test]
fn unsharded_note_names_the_configured_planner_code() {
    let env =
        setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\nplanner_exit_unsharded = 5\n");
    let o = go(&env, LIST, &[("STUB_SHARD_EXIT", "5")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    let shard = r["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == "shard")
        .unwrap();
    assert_eq!(shard["status"], "unsharded");
    assert_eq!(shard["exit_code"], 5);
    let note = shard["note"].as_str().unwrap();
    assert!(note.contains("exit 5"), "{note}");
    assert!(!note.contains("exit 3"), "{note}");
    assert_eq!(calls(&env, "eb.calls").len(), 2);
}

#[test]
fn sharded_plan_admits_each_unit_with_its_footprint() {
    let env = setup(&format!(
        "[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n{ADMISSION}"
    ));
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["sharded"], true);
    assert_eq!(r["lines"][0]["unit"], "shard-01");
    let c = calls(&env, "eb-stack.calls");
    let admits: Vec<&String> = c.iter().filter(|l| l.starts_with("admit")).collect();
    assert_eq!(admits.len(), 2);
    assert!(admits[0].contains("--footprint 111"));
    assert!(admits[1].contains("--footprint 222"));
}

/// Lmod's JSON interface: purge unsets EASYBUILD_FILTER_DEPS, and
/// EESSI-extend sets it when it loads.
const MODULE_INIT: &str = r#"#!/bin/sh
shift
case "$1" in
  purge) echo '{"env":{},"unset":["EASYBUILD_FILTER_DEPS"],"_mlstatus":true}' ;;
  load)
    echo "$2" >> "$STUB_DIR/module.loads"
    if [ "$2" = EESSI-extend ]; then
      echo '{"env":{"EASYBUILD_FILTER_DEPS":"M4,Bison"},"unset":{},"_mlstatus":true}'
    else
      echo '{"env":{},"unset":{},"_mlstatus":true}'
    fi ;;
esac
"#;

#[test]
fn shard_planner_runs_inside_the_module_wrapper() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let lmod = env.dir.path().join("lmod");
    write_exec(&lmod, MODULE_INIT);
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "init = []",
        &format!(
            "init = [\"EESSI/2026.06\", \"EESSI-extend\"]\nlmod_cmd = \"{}\"",
            lmod.display()
        ),
    );
    std::fs::write(&env.site, text).unwrap();
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(file_text(&env, "shard.filterdeps").trim(), "M4,Bison");
    assert_eq!(
        calls(&env, "module.loads")[..2],
        ["EESSI/2026.06", "EESSI-extend"]
    );
}

#[test]
fn shard_failure_exits_one() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let o = go(&env, LIST, &[("STUB_SHARD", "fail")]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
}

/// Rewrites the site file's `@ROOT@` to the test directory.
fn rooted(env: &Env) -> String {
    let r = env.dir.path().display().to_string();
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("@ROOT@", &r);
    std::fs::write(&env.site, text).unwrap();
    r
}

#[test]
fn shard_phase_leaves_out_installed_modules_dirs_not_created_yet() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\ninstalled_modules_dirs = [\"@ROOT@/eessi/modules/all\", \"@ROOT@/site/modules/all\"]\ninstalled_modules_dirs_from_env = [\"STUB_MODS\"]\n");
    let r = rooted(&env);
    std::fs::create_dir_all(format!("{r}/eessi/modules/all")).unwrap();
    let user = format!("{r}/user/modules/all");
    let o = go(&env, LIST, &[("STUB_MODS", user.as_str())]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "eb-stack.calls");
    let dirs: Vec<&str> = c[0]
        .split(" --installed-modules-dir ")
        .skip(1)
        .map(|d| d.split(' ').next().unwrap())
        .collect();
    assert_eq!(dirs, [format!("{r}/eessi/modules/all")], "{c:?}");
    for d in ["site", "user"] {
        assert!(
            o.stderr.contains(&format!(
                "WARN [shard] cpu: {r}/{d}/modules/all does not exist; no module counts as installed there"
            )),
            "{}",
            o.stderr
        );
    }
    assert_eq!(calls(&env, "eb.calls").len(), 2);
}

#[test]
fn tool_below_min_version_exits_two_before_any_work() {
    let env = setup("");
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("min_version = \"0.2\"", "min_version = \"9.0\"");
    std::fs::write(&env.site, text).unwrap();
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 2, "{}", o.stderr);
    assert!(o.stderr.contains("below min_version"), "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn keep_failed_runs_with_the_basic_output_style() {
    let env = setup("");
    write_exec(
        &env.stubs.join("eb-keep-logs"),
        r#"#!/bin/sh
case "$1" in --version) echo "eb-keep-logs 0.2.0"; exit 0;; esac
echo "$1 ${EASYBUILD_OUTPUT_STYLE:-unset}" >> "$STUB_DIR/keeplogs.style"
"#,
    );
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\n",
        &[
            ("STUB_EB_FAIL", "Foo-1.0-foss-2025a"),
            ("EASYBUILD_OUTPUT_STYLE", "rich"),
        ],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert_eq!(calls(&env, "keeplogs.style"), ["failed basic"]);
    assert!(
        file_text(&env, "env.build.Foo-1.0-foss-2025a").contains("EASYBUILD_OUTPUT_STYLE=rich"),
        "the build keeps the style it was given"
    );
}

#[test]
fn sigterm_is_forwarded_and_exit_is_143() {
    let env = setup("");
    let ready = common::ReadyFifo::open(&env.dir.path().join("ready.fifo"));
    let mut child = driver(
        &env,
        LIST,
        &[("STUB_EB_SLEEP", "1"), ("STUB_READY_FIFO", ready.path())],
        &[],
    );
    ready.wait();
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(143));
    assert!(env.dir.path().join("termed").exists(), "child saw SIGTERM");
    assert_eq!(calls(&env, "eb.calls").len(), 1, "no further line started");
    let r: Value =
        serde_json::from_str(&std::fs::read_to_string(env.dir.path().join("result.json")).unwrap())
            .unwrap();
    assert_eq!(r["exit_code"], 143);
    assert_eq!(r["interrupted_by"], "SIGTERM");
    let lines = r["lines"].as_array().unwrap();
    assert_eq!(lines.len(), 2, "{lines:?}");
    assert_eq!(lines[0]["easyconfig"], "Foo-1.0-foss-2025a.eb");
    assert_eq!(lines[1]["status"], "skipped");
    assert_eq!(lines[1]["easyconfig"], "Bar-2.0-foss-2025a.eb");
}

#[test]
fn a_result_that_cannot_be_written_does_not_replace_the_signal_exit() {
    let env = setup("");
    std::fs::create_dir(env.dir.path().join("result.json")).unwrap();
    let ready = common::ReadyFifo::open(&env.dir.path().join("ready.fifo"));
    let child = driver(
        &env,
        LIST,
        &[("STUB_EB_SLEEP", "1"), ("STUB_READY_FIFO", ready.path())],
        &[],
    );
    ready.wait();
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    let out = finish(&env, child);
    assert_eq!(out.code, 143, "{}", out.stderr);
    assert!(out.stderr.contains("result.json"), "{}", out.stderr);
}

#[test]
fn a_result_that_cannot_be_written_fails_a_run_that_no_signal_ended() {
    let env = setup("");
    std::fs::create_dir(env.dir.path().join("result.json")).unwrap();
    let out = go(&env, LIST, &[]);
    assert_eq!(out.code, 1, "{}", out.stderr);
    assert!(out.stderr.contains("result.json"), "{}", out.stderr);
}

#[test]
fn sigterm_during_source_prefetch_records_every_line() {
    let env = setup("[sources]\n");
    let ready = common::ReadyFifo::open(&env.dir.path().join("ready.fifo"));
    let mut child = driver(
        &env,
        LIST,
        &[("STUB_EB_SLEEP", "1"), ("STUB_READY_FIFO", ready.path())],
        &[],
    );
    ready.wait();
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(143));
    let result: Value =
        serde_json::from_str(&std::fs::read_to_string(env.dir.path().join("result.json")).unwrap())
            .unwrap();
    let lines = result["lines"].as_array().unwrap();
    assert_eq!(lines.len(), 2, "{lines:?}");
    assert_eq!(lines[0]["easyconfig"], "Foo-1.0-foss-2025a.eb");
    assert_eq!(lines[0]["phase"], "sources");
    assert_eq!(lines[0]["status"], "failed");
    assert_eq!(lines[0]["exit_code"], 143);
    assert_eq!(lines[1]["easyconfig"], "Bar-2.0-foss-2025a.eb");
    assert_eq!(lines[1]["status"], "skipped");
}

#[test]
fn sigterm_reaches_descendants_of_the_running_command() {
    let env = setup("");
    write_exec(
        &env.dir.path().join("descendant"),
        r#"#!/bin/sh
trap 'echo term > "$STUB_DIR/descendant.termed"; printf x > "$STUB_TERM_FIFO"; exit 0' TERM
printf x > "$STUB_READY_FIFO"
while [ -d "$STUB_DIR" ]; do
  sleep 3600 &
  pid=$!
  wait $pid
done
"#,
    );
    let ready = common::ReadyFifo::open(&env.dir.path().join("descendant.ready.fifo"));
    let term = common::ReadyFifo::open(&env.dir.path().join("descendant.term.fifo"));
    let mut child = driver(
        &env,
        LIST,
        &[
            ("STUB_EB_DESCENDANT", "1"),
            ("STUB_READY_FIFO", ready.path()),
            ("STUB_TERM_FIFO", term.path()),
        ],
        &[],
    );
    ready.wait();
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    term.wait();
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(143));
    assert!(
        env.dir.path().join("descendant.termed").is_file(),
        "SIGTERM did not reach the running command's descendant"
    );
}

#[test]
fn dry_run_default_output_remains_byte_for_byte_unchanged() {
    let env = setup("");
    let c = driver(&env, LIST, &[], &["--dry-run"]);
    let o = c.wait_with_output().unwrap();
    assert_eq!(o.status.code(), Some(0));
    assert_eq!(o.stdout, historical_dry_run(&env).as_bytes());
    assert_eq!(o.stderr, b"INFO [run] cpu: dry run: nothing executed\n");
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn dry_run_succeeds_when_its_output_consumer_closes() {
    let env = setup("");
    let c = driver(&env, LIST, &[("DRIVER_CLOSED_STDOUT", "1")], &["--dry-run"]);
    let o = c.wait_with_output().unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    assert_eq!(o.stderr, b"INFO [run] cpu: dry run: nothing executed\n");
}

fn historical_dry_run(env: &Env) -> String {
    let root = env.dir.path().display();
    let keep_logs = env.stubs.join("eb-keep-logs");
    let keep_logs = keep_logs.display();
    format!(
        concat!(
            "[preflight] {keep_logs} --version\n",
            "# [licences] not configured\n",
            "# [shard] not configured\n",
            "# [sources] not configured\n",
            "# [admission] not configured\n",
            "[build] eb Foo-1.0-foss-2025a.eb --tmp-logdir={root}/logs/20260101_000000/cpu/easybuild-logs/Foo-1.0-foss-2025a\n",
            "[build] EASYBUILD_OUTPUT_STYLE=basic {keep_logs} failed '<exit-status>' Foo-1.0-foss-2025a {root}/logs/20260101_000000/cpu {root}/logs/20260101_000000/cpu/easybuild-logs/Foo-1.0-foss-2025a\n",
            "[build] eb Bar-2.0-foss-2025a.eb --tmp-logdir={root}/logs/20260101_000000/cpu/easybuild-logs/Bar-2.0-foss-2025a\n",
            "[build] EASYBUILD_OUTPUT_STYLE=basic {keep_logs} failed '<exit-status>' Bar-2.0-foss-2025a {root}/logs/20260101_000000/cpu {root}/logs/20260101_000000/cpu/easybuild-logs/Bar-2.0-foss-2025a\n",
            "# [checks] not configured\n",
            "# [caches] not configured\n",
            "# [logs] not configured\n",
        ),
        keep_logs = keep_logs,
        root = root,
    )
}

#[test]
fn plan_out_records_the_run_plan_without_changing_dry_run_output() {
    let env = setup("");
    let plan = env.dir.path().join("run-plan.json");
    std::fs::write(&plan, b"complete old plan\n").unwrap();
    let old_inode = std::fs::metadata(&plan).unwrap().ino();
    let o = driver(
        &env,
        LIST,
        &[],
        &["--dry-run", "--plan-out", plan.to_str().unwrap()],
    )
    .wait_with_output()
    .unwrap();
    assert_eq!(o.status.code(), Some(0));
    assert_eq!(o.stdout, historical_dry_run(&env).as_bytes());
    assert_eq!(o.stderr, b"INFO [run] cpu: dry run: nothing executed\n");
    assert!(calls(&env, "eb.calls").is_empty());
    assert_ne!(std::fs::metadata(&plan).unwrap().ino(), old_inode);
    let bytes = std::fs::read(&plan).unwrap();
    assert!(bytes.ends_with(b"\n"));
    let value: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(value["kind"], "plan");
    assert_eq!(value["target"], "cpu");
    assert_eq!(value["run_id"], "r1");
    assert_eq!(value["lines"], 2);
    assert_eq!(
        value["log_dir"],
        env.dir
            .path()
            .join("logs/20260101_000000/cpu")
            .display()
            .to_string()
    );
}

#[test]
fn plan_out_failure_starts_no_phase_command() {
    let env = setup("");
    let plan = env.dir.path().join("absent/run-plan.json");
    let o = finish(
        &env,
        driver(&env, LIST, &[], &["--plan-out", plan.to_str().unwrap()]),
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(o.stderr.contains("cannot write plan"), "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn a_real_run_writes_its_plan() {
    let env = setup("");
    let plan = env.dir.path().join("run-plan.json");
    let o = finish(
        &env,
        driver(&env, LIST, &[], &["--plan-out", plan.to_str().unwrap()]),
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 2);
    let value: Value = serde_json::from_slice(&std::fs::read(plan).unwrap()).unwrap();
    assert_eq!(value["kind"], "plan");
    assert_eq!(value["target"], "cpu");
    assert_eq!(value["run_id"], "r1");
}

#[test]
fn oom_preflight_skips_every_build_when_eb_stack_reports_a_risk() {
    let env = setup("");
    use_eb_stack_from_path(&env);
    let o = finish(
        &env,
        driver(
            &env,
            LIST,
            &[("STUB_OOM_COUNT", "2")],
            &["--oom-preflight", "--node", "16:32768:x86_64/amd/zen4"],
        ),
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
    assert_eq!(
        file_text(&env, "oom.node").trim(),
        "16:32768:x86_64/amd/zen4"
    );
    let plan = file_text(&env, "oom-plan.yml");
    assert!(plan.contains("Foo-1.0-foss-2025a.eb"), "{plan}");
    assert!(plan.contains("Bar-2.0-foss-2025a.eb"), "{plan}");
    let r = o.result.unwrap();
    assert_eq!(r["counts"]["skipped"], 2);
    assert_eq!(result_phase(&r, "preflight")["status"], "refused");
    assert_eq!(result_phase(&r, "build")["status"], "skipped");
    assert!(
        o.stderr.contains(
            "OOM preflight found 2 risk(s) for node 16:32768:x86_64/amd/zen4; build skipped"
        ),
        "{}",
        o.stderr
    );
}

#[test]
fn oom_preflight_continues_only_from_eb_stacks_zero_count() {
    let env = setup("");
    use_eb_stack_from_path(&env);
    let o = finish(
        &env,
        driver(&env, LIST, &[], &["--oom-preflight", "--node", "8:65536"]),
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 2);
    assert_eq!(
        calls(&env, "eb-stack.calls")[0],
        "oom --easystack ".to_string()
            + &env
                .dir
                .path()
                .join("logs/20260101_000000/cpu/oom-preflight.yml")
                .display()
                .to_string()
            + " --node 8:65536"
    );
}

#[test]
fn malformed_oom_output_fails_closed_before_a_build() {
    let env = setup("");
    use_eb_stack_from_path(&env);
    let o = finish(
        &env,
        driver(
            &env,
            LIST,
            &[("STUB_OOM_OUTPUT", "fits=2 builds=2 nodes=1")],
            &["--oom-preflight", "--node", "8:65536"],
        ),
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
    assert!(o.stderr.contains("printed no `oom=N` line"), "{}", o.stderr);
}

#[test]
fn dry_runs_and_input_errors_leave_the_result_file_alone() {
    let env = setup("");
    let old = serde_json::json!({"kind": "an earlier run"});
    std::fs::write(env.dir.path().join("result.json"), old.to_string()).unwrap();
    let o = finish(&env, driver(&env, LIST, &[], &["--dry-run"]));
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(o.result.as_ref(), Some(&old));
    let o = go(&env, "\n", &[]);
    assert_eq!(o.code, 2, "{}", o.stderr);
    assert_eq!(o.result.as_ref(), Some(&old));
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(o.result.unwrap()["kind"], "result");
}

fn staged_or_plain(env: &Env, line: &str) -> (usize, usize) {
    let o = go(env, line, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    (
        calls(env, "staged.calls").len(),
        calls(env, "eb.calls").len(),
    )
}

#[test]
fn staged_rebuild_needs_all_three_conditions() {
    // all three: enabled, whole option, module installed
    for opt in ["--rebuild", "-f", "--force"] {
        let env = setup("[rebuild]\nstaged = true\n");
        install_module(&env, "Foo/1.0-foss-2025a.lua");
        assert_eq!(
            staged_or_plain(&env, &format!("Foo-1.0-foss-2025a.eb {opt}\n")),
            (1, 0),
            "{opt}"
        );
    }
    // a module file without the .lua extension counts
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (1, 0)
    );
    // module not installed
    let env = setup("[rebuild]\nstaged = true\n");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (0, 1)
    );
    // no rebuild option
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --robot\n"),
        (0, 1)
    );
    // staged = false
    let env = setup("[rebuild]\nstaged = false\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (0, 1)
    );
    // no [rebuild] section
    let env = setup("");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (0, 1)
    );
}

#[test]
fn lookalike_options_do_not_trigger_staged_rebuild() {
    for opt in [
        "--force-download",
        "--rebuild-from-scratch",
        "--forcefoo",
        "-fx",
    ] {
        let env = setup("[rebuild]\nstaged = true\n");
        install_module(&env, "Foo/1.0-foss-2025a.lua");
        assert_eq!(
            staged_or_plain(&env, &format!("Foo-1.0-foss-2025a.eb {opt}\n")),
            (0, 1),
            "{opt}"
        );
    }
}

#[test]
fn a_staged_line_records_that_it_ran_through_eb_staged_rebuild() {
    let list = "Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb\n";
    for (code, status) in [("0", "success"), ("1", "failed")] {
        // a fresh site: the staged stub refuses a run id it has already seen
        let env = setup("[rebuild]\nstaged = true\n");
        install_module(&env, "Foo/1.0-foss-2025a.lua");
        let o = go(&env, list, &[("STUB_STAGED_CODE", code)]);
        let r = o.result.unwrap();
        let staged = &r["lines"][0];
        assert_eq!(staged["status"], status, "{}", o.stderr);
        assert!(
            staged["note"]
                .as_str()
                .is_some_and(|n| n.contains("eb-staged-rebuild")),
            "{staged}"
        );
        assert_eq!(r["lines"][1]["status"], "success");
        assert!(r["lines"][1].get("note").is_none(), "{}", r["lines"][1]);
    }
}

#[test]
fn a_rebuild_that_installs_its_module_ran_as_plain_eb() {
    // No module file before the build, so plain eb runs; the module file it
    // installs does not make the line a staged rebuild after the fact.
    for (code, status, exit) in [("0", "success", 0), ("2", "failed", 1)] {
        let env = setup("[rebuild]\nstaged = true\n");
        let o = go(
            &env,
            "Foo-1.0-foss-2025a.eb --rebuild\n",
            &[
                ("STUB_EB_INSTALLS", "Foo/1.0-foss-2025a.lua"),
                ("STUB_EB_CODE", code),
            ],
        );
        assert_eq!(o.code, exit, "{}", o.stderr);
        let r = o.result.unwrap();
        let line = &r["lines"][0];
        assert_eq!(line["status"], status, "{line}");
        assert_eq!(line["exit_code"], code.parse::<i64>().unwrap(), "{line}");
        assert!(line.get("note").is_none(), "{line}");
        assert!(calls(&env, "staged.calls").is_empty());
        assert_eq!(calls(&env, "eb.calls").len(), 1);
    }
}

#[test]
fn target_can_override_staged() {
    let env = setup("[rebuild]\nstaged = true\n");
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("name = \"cpu\"", "name = \"cpu\"\nstaged = false");
    std::fs::write(&env.site, text).unwrap();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (0, 1)
    );
}

#[test]
fn staged_rebuild_takes_the_ledger_config_of_its_target() {
    let rebuild = "[rebuild]\nstaged = true\nledger_config = \"/etc/eb/ledger.json\"\n";
    let env = setup(rebuild);
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (1, 0)
    );
    let c = calls(&env, "staged.calls");
    assert!(
        c[0].contains(" --ledger-config /etc/eb/ledger.json -- "),
        "{c:?}"
    );
    // the target's own configuration wins
    let env = setup(rebuild);
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "name = \"cpu\"",
        "name = \"cpu\"\nledger_config = \"/etc/eb/ledger-cpu.json\"",
    );
    std::fs::write(&env.site, text).unwrap();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    assert_eq!(
        staged_or_plain(&env, "Foo-1.0-foss-2025a.eb --rebuild\n"),
        (1, 0)
    );
    let c = calls(&env, "staged.calls");
    assert!(
        c[0].contains(" --ledger-config /etc/eb/ledger-cpu.json -- "),
        "{c:?}"
    );
}

#[test]
fn staged_rebuild_gets_the_target_roots() {
    // defaults: <install_root>/software and <install_root>/modules
    let env = setup("[rebuild]\nstaged = true\n");
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let root = env.dir.path().display().to_string();
    let c = calls(&env, "staged.calls");
    assert_eq!(c.len(), 1);
    assert!(
        c[0].contains(&format!("--software {root}/install/software ")),
        "{c:?}"
    );
    assert!(
        c[0].contains(&format!("--modules {root}/install/modules ")),
        "{c:?}"
    );

    // overrides: both values reach the tool and the installed check reads
    // the overridden modules root
    let env = setup("[rebuild]\nstaged = true\n");
    let r = env.dir.path().display().to_string();
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "name = \"cpu\"",
        &format!(
            "name = \"cpu\"\nsoftware_root = \"{r}/live/sw\"\nmodules_root = \"{r}/live/mod\""
        ),
    );
    std::fs::write(&env.site, text).unwrap();
    // a module under the default root does not count
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(calls(&env, "staged.calls").is_empty());
    // a module under the overridden root does
    let m = env.dir.path().join("live/mod/all/Foo");
    std::fs::create_dir_all(&m).unwrap();
    std::fs::write(m.join("1.0-foss-2025a.lua"), "-- module\n").unwrap();
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "staged.calls");
    assert_eq!(c.len(), 1);
    assert!(c[0].contains(&format!("--software {r}/live/sw ")), "{c:?}");
    assert!(c[0].contains(&format!("--modules {r}/live/mod ")), "{c:?}");
}

#[test]
fn an_eessi_site_install_stages_into_the_tree_eessi_extend_names() {
    // EESSI-extend sets EASYBUILD_INSTALLPATH when it loads, for the line's
    // CPU and accelerator, and that is where the line's module and software
    // are, not under the target's roots.
    let env = setup("[rebuild]\nstaged = true\n\n[modules.eessi]\nsite_install = true\n");
    let r = env.dir.path().display().to_string();
    let eessi = format!("{r}/eessi/versions/2026.06/software/linux/x86_64/amd/zen4");
    let lmod = env.dir.path().join("lmod");
    write_exec(
        &lmod,
        &format!(
            "#!/bin/sh\nshift\necho \"$*\" >> \"$STUB_DIR/module.calls\"\ncase \"$*\" in\n  \"load EESSI-extend/2026.06-easybuild\") echo '{{\"env\":{{\"EASYBUILD_INSTALLPATH\":\"{eessi}\"}},\"unset\":{{}},\"_mlstatus\":true}}' ;;\n  *) echo '{{\"env\":{{}},\"unset\":{{}},\"_mlstatus\":true}}' ;;\nesac\n"
        ),
    );
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "[modules]\ninit = []",
        &format!(
            "[modules]\nlmod_cmd = {:?}\ninit = [\"EESSI/2026.06\", \"EESSI-extend/2026.06-easybuild\"]",
            lmod.display().to_string()
        ),
    );
    std::fs::write(&env.site, text).unwrap();

    // A module under the target's modules root is not the line's.
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(calls(&env, "staged.calls").is_empty());
    assert!(
        o.stderr
            .contains("<EASYBUILD_INSTALLPATH>/modules/all/Foo/1.0-foss-2025a"),
        "{}",
        o.stderr
    );

    // One in the EESSI tree is, and the staged rebuild gets that tree.
    let m = std::path::PathBuf::from(format!("{eessi}/modules/all/Foo"));
    std::fs::create_dir_all(&m).unwrap();
    std::fs::create_dir_all(format!("{eessi}/software")).unwrap();
    std::fs::write(m.join("1.0-foss-2025a.lua"), "-- module\n").unwrap();
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "staged.calls");
    assert_eq!(c.len(), 1, "{c:?}");
    let phys = std::fs::canonicalize(&eessi).unwrap().display().to_string();
    assert!(
        c[0].contains(&format!("--software {phys}/software ")),
        "{c:?}"
    );
    assert!(
        c[0].contains(&format!("--modules {phys}/modules ")),
        "{c:?}"
    );
}

#[test]
fn target_paths_reach_eb_and_eb_staged_rebuild() {
    let env = setup("[rebuild]\nstaged = true\n");
    let r = env.dir.path().display().to_string();
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace(
            &format!("build_path = \"{r}/build\""),
            &format!(
                "build_path = \"{r}/build/{{target}}\"\nsource_paths = [\"{r}/sources/{{target}}\", \"{r}/sources\"]"
            ),
        )
        .replace(
            "staged = true",
            &format!("staged = true\nstate_root = \"{r}/state/{{target}}\""),
        );
    std::fs::write(&env.site, text).unwrap();
    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb\n",
        &[],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let eb_env = file_text(&env, "env.build.Bar-2.0-foss-2025a");
    assert!(
        eb_env.contains(&format!("EASYBUILD_BUILDPATH={r}/build/cpu\n")),
        "{eb_env}"
    );
    assert!(
        eb_env.contains(&format!(
            "EASYBUILD_SOURCEPATH={r}/sources/cpu:{r}/sources\n"
        )),
        "{eb_env}"
    );
    let c = calls(&env, "staged.calls");
    assert!(
        c[0].contains(&format!(" --state-root {r}/state/cpu ")),
        "{c:?}"
    );
}

#[test]
fn job_id_must_be_a_positive_integer_without_leading_zero() {
    for bad in ["", "0123", "abc", "0", "12x"] {
        let env = setup(ADMISSION);
        let o = go(&env, LIST, &[("SLURM_JOB_ID", bad)]);
        assert_eq!(o.code, 78, "{bad:?}: {}", o.stderr);
        assert!(calls(&env, "eb.calls").is_empty());
        assert!(
            calls(&env, "eb-stack.calls").is_empty(),
            "no admit before the id is valid"
        );
    }
    let env = setup(ADMISSION);
    let o = go(&env, LIST, &[("SLURM_JOB_ID", "987")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "eb-stack.calls");
    assert!(c[0].contains("--job 987"), "{c:?}");
    assert!(c[0].contains("--footprint 500"), "{c:?}");
}

#[test]
fn logs_go_under_stamp_and_target() {
    let env = setup("");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["run_id"], "r1");
    let log = r["lines"][0]["log"].as_str().unwrap();
    assert!(log.contains("/logs/20260101_000000/cpu/"), "{log}");
}

#[test]
fn a_log_stamp_must_name_a_run_directory() {
    // `eb-keep-logs rotate` ages only directories named YYYYMMDD_HHMMSS
    // with a real date, and the stamp is a path component under log_root.
    for bad in [
        "",
        "2026-01-01",
        "20260101",
        "20261301_000000",
        "20260230_000000",
        "20260101_240000",
        "../20260101_000000",
        "20260101_000000/x",
    ] {
        let env = setup("");
        let o = finish(&env, driver(&env, LIST, &[], &["--log-stamp", bad]));
        assert_eq!(o.code, 2, "{bad:?}: {}", o.stderr);
        assert!(o.stderr.contains("--log-stamp"), "{bad:?}: {}", o.stderr);
        assert!(calls(&env, "eb.calls").is_empty(), "{bad:?}");
        assert!(!env.dir.path().join("20260101_000000").exists(), "{bad:?}");
    }
}

#[test]
fn rotate_counts_run_ages_in_utc() {
    let env = setup("[logs.rotate]\ncompress_after_days = 30\n");
    write_exec(
        &env.stubs.join("eb-keep-logs"),
        &keep_logs("echo \"$1 ${TZ:-unset}\" >> \"$STUB_DIR/keeplogs.tz\"\n"),
    );
    let o = go(&env, LIST, &[("TZ", "America/Los_Angeles")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "keeplogs.tz"), ["rotate UTC"]);
    assert_eq!(calls(&env, "keeplogs.help"), ["UTC"]);
}

const ROTATE: &str = "[logs.rotate]\ncompress_after_days = 3\n";

fn rotations(env: &Env) -> Vec<String> {
    calls(env, "keeplogs.calls")
        .into_iter()
        .filter(|c| c.starts_with("rotate "))
        .collect()
}

/// eb-keep-logs passes over at most the run that it writes into itself, and
/// a run that began on an earlier day in UTC is old enough to compress.
#[test]
fn a_run_skips_its_rotation_while_another_run_holds_the_log_root() {
    let env = setup(ROTATE);
    let r = env.dir.path().display().to_string();
    let lock = format!("{r}/logs/.eb-pipeline-rotate.lock");
    std::fs::create_dir(env.dir.path().join("logs")).unwrap();
    let live = common::LockHolder::shared(Path::new(&lock));
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(rotations(&env).is_empty());
    let why = format!(
        "another run under {r}/logs holds {lock}, live or rotating; the rotation is left to a run that ends alone"
    );
    let logs = result_phase(o.result.as_ref().unwrap(), "logs");
    assert_eq!(logs["status"], "skipped");
    assert_eq!(logs["note"], why);
    assert!(
        o.stderr
            .contains(&format!("INFO [logs] cpu: rotation skipped: {why}\n")),
        "{}",
        o.stderr
    );
    assert!(calls(&env, "keeplogs.help").is_empty());

    live.release();
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let logs = result_phase(o.result.as_ref().unwrap(), "logs");
    assert_eq!(logs["status"], "ok");
    assert!(logs.get("note").is_none(), "{logs}");
    assert_eq!(
        rotations(&env),
        [format!(
            "rotate {r}/logs --compress-after 3 --lock-timeout 0"
        )]
    );
    assert_eq!(calls(&env, "keeplogs.help"), ["UTC"]);
}

#[test]
fn a_run_waits_to_start_while_another_run_rotates() {
    let env = setup(ROTATE);
    let r = env.dir.path().display().to_string();
    let lock = format!("{r}/logs/.eb-pipeline-rotate.lock");
    std::fs::create_dir(env.dir.path().join("logs")).unwrap();
    let rotating = hold_lock(Path::new(&lock), false);
    let lock_path = std::fs::canonicalize(&lock).unwrap();
    let mut child = driver(&env, LIST, &[], &[]);
    wait_until_lock_fd(&mut child, &lock_path);
    assert!(child.try_wait().unwrap().is_none(), "the run ended");
    let idle = calls(&env, "eb.calls").is_empty();
    if !idle {
        kill_and_reap(&mut child);
    }
    assert!(idle, "a line started");
    drop(rotating);
    let o = finish(&env, child);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 2);
    assert_eq!(result_phase(&o.result.unwrap(), "logs")["status"], "ok");
    assert!(
        o.stderr.contains(&format!(
            "INFO [logs] cpu: waiting: another run rotates and holds {lock}\n"
        )),
        "{}",
        o.stderr
    );
}

#[test]
fn a_signal_stops_a_run_that_waits_for_a_rotation() {
    let env = setup(ROTATE);
    std::fs::create_dir(env.dir.path().join("logs")).unwrap();
    let lock = env.dir.path().join("logs/.eb-pipeline-rotate.lock");
    let _rotating = hold_lock(&lock, false);
    let lock = std::fs::canonicalize(&lock).unwrap();
    let mut child = driver(&env, LIST, &[], &[]);
    wait_until_lock_fd(&mut child, &lock);
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    let o = finish(&env, child);
    assert_eq!(o.code, 143, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty(), "a line started");
    let r = o.result.unwrap();
    assert_eq!(r["interrupted_by"], "SIGTERM");
    assert_eq!(result_phase(&r, "logs")["status"], "interrupted");
}

#[test]
fn a_signal_while_waiting_for_the_summary_lock_preserves_signal_exit() {
    let env = setup(ROTATE);
    let lock = env.dir.path().join("logs/20260101_000000/.summary.lock");
    std::fs::create_dir_all(lock.parent().unwrap()).unwrap();
    let held = hold_lock(&lock, false);
    let lock = std::fs::canonicalize(&lock).unwrap();
    let mut child = driver(&env, LIST, &[], &[]);
    wait_until_lock_fd(&mut child, &lock);
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    drop(held);
    let o = finish(&env, child);
    assert_eq!(o.code, 143, "{}", o.stderr);
    let r = o.result.unwrap();
    assert_eq!(r["interrupted_by"], "SIGTERM", "{r}");
    assert_eq!(r["exit_code"], 143, "{r}");
    let summary_path = env.dir.path().join("logs/20260101_000000/summary.json");
    assert!(
        summary_path.is_file(),
        "{} was not written",
        summary_path.display()
    );
    let summary: Value = serde_json::from_str(&std::fs::read_to_string(&summary_path).unwrap())
        .unwrap_or_else(|e| panic!("{}: {e}", summary_path.display()));
    let target = summary["targets"]
        .as_array()
        .and_then(|targets| targets.iter().find(|target| target["name"] == "cpu"))
        .unwrap_or_else(|| panic!("no cpu target in {summary_path:?}"));
    assert_eq!(target["interrupted_by"], "SIGTERM", "{target}");
    assert_eq!(target["exit_code"], 143, "{target}");
}

/// eb-keep-logs rewrites a `.licensed-logs` from what it read before, so
/// two rotations at once lose each other's renames.
#[test]
fn two_targets_that_end_together_rotate_once() {
    let env = setup(ROTATE);
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "[[targets]]\nname = \"cpu\"",
        "[[targets]]\nname = \"cpu\"\n[[targets]]\nname = \"gpu\"",
    );
    std::fs::write(&env.site, text).unwrap();
    // Each build blocks on a pipe until the other target has entered, so
    // both runs are live before either ends. The shared rotation lock is
    // still held then, and the run that reaches rotation second is the one
    // that rotates.
    write_exec(
        &env.stubs.join("eb"),
        r#"#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/eb.calls"
echo "$EB_PIPELINE_TARGET" >> "$D/eb.targets"
case "$EB_PIPELINE_TARGET" in
  cpu) other=gpu ;;
  *) other=cpu ;;
esac
printf 'x\n' > "$D/entered.$other" &
read _ < "$D/entered.$EB_PIPELINE_TARGET"
wait
exit 0
"#,
    );
    write_exec(
        &env.stubs.join("eb-keep-logs"),
        &keep_logs(
            r#"D="${STUB_DIR:?}"
[ -e "$D/rotating" ] && echo "$EB_PIPELINE_TARGET" >> "$D/keeplogs.overlap"
: > "$D/rotating"
me="$D/keeplogs.inflight.$EB_PIPELINE_TARGET"
: > "$me"
echo "$*" >> "$D/keeplogs.calls"
echo "$EB_PIPELINE_TARGET entered" >> "$D/keeplogs.wait"
rm -f "$D/rotating" "$me"
"#,
        ),
    );
    let root = env.dir.path();
    for name in ["entered.cpu", "entered.gpu"] {
        common::make_fifo(&root.join(name));
    }
    std::fs::write(root.join("list.txt"), LIST).unwrap();
    let path = format!(
        "{}:{}",
        env.stubs.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    let kids: Vec<_> = ["cpu", "gpu"]
        .into_iter()
        .map(|t| {
            let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
            c.args(["run", "--site"])
                .arg(&env.site)
                .args(["--target", t, "--build-type", "production"])
                .args([
                    "--run-id",
                    &format!("r-{t}"),
                    "--log-stamp",
                    "20260101_000000",
                ])
                .arg("--list")
                .arg(root.join("list.txt"))
                .arg("--result")
                .arg(root.join(format!("result-{t}.json")))
                .env("PATH", &path)
                .env("STUB_DIR", root)
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            (t, c.spawn().unwrap())
        })
        .collect();
    let outputs: Vec<_> = kids
        .into_iter()
        .map(|(t, kid)| (t, kid.wait_with_output()))
        .collect();
    let mut status = Vec::new();
    for (t, o) in outputs {
        let o = o.unwrap();
        let stderr = String::from_utf8_lossy(&o.stderr);
        assert_eq!(o.status.code(), Some(0), "{t}: {stderr}");
        let text = std::fs::read_to_string(root.join(format!("result-{t}.json"))).unwrap();
        let r: Value = serde_json::from_str(&text).unwrap();
        status.push(
            result_phase(&r, "logs")["status"]
                .as_str()
                .unwrap()
                .to_string(),
        );
    }
    status.sort();
    assert_eq!(status, ["ok", "skipped"]);
    assert_eq!(rotations(&env).len(), 1, "{:?}", rotations(&env));
    assert!(calls(&env, "keeplogs.overlap").is_empty());
    let waits = calls(&env, "keeplogs.wait");
    assert!(
        !waits.is_empty(),
        "the rotation never waited for its sibling"
    );
    assert!(
        waits.iter().all(|wait| !wait.contains(" timeout ")),
        "the rotation timed out instead of observing its sibling: {waits:?}"
    );
}

/// An eb-keep-logs `rotate` that exits with `STUB_ROTATE_EXIT`, saying what
/// eb-keep-logs says when another rotate holds its lock.
const ROTATE_EXITS: &str = r#"echo "$*" >> "$STUB_DIR/keeplogs.calls"
[ "$1" = rotate ] || exit 0
echo "eb-keep-logs: another rotate holds the lock $2/.eb-keep-logs-rotate.lock; gave up after 0 s (--lock-timeout)" >&2
exit "${STUB_ROTATE_EXIT:?}"
"#;

/// An eb-keep-logs `rotate` that takes `ROOT/.eb-keep-logs-rotate.lock` as
/// eb-keep-logs does: it waits `--lock-timeout` seconds for it, 600 without
/// the option, and then exits 75.
const ROTATE_LOCKS: &str = r#"echo "$*" >> "$STUB_DIR/keeplogs.calls"
[ "$1" = rotate ] || exit 0
root="$2"; wait=600; prev=""
for a in "$@"; do [ "$prev" = --lock-timeout ] && wait="$a"; prev="$a"; done
exec 9>>"$root/.eb-keep-logs-rotate.lock"
flock -w "$wait" -E 75 9 || {
  echo "eb-keep-logs: another rotate holds the lock $root/.eb-keep-logs-rotate.lock; gave up after $wait s (--lock-timeout)" >&2
  exit 75
}
"#;

/// eb-keep-logs exits 75 when another rotate of the tree holds its lock past
/// `--lock-timeout`, and has then changed nothing.
#[test]
fn a_rotate_that_waits_out_the_lock_of_another_is_skipped() {
    let env = setup(ROTATE);
    write_exec(&env.stubs.join("eb-keep-logs"), &keep_logs(ROTATE_EXITS));
    let r = env.dir.path().display().to_string();
    let o = go(&env, LIST, &[("STUB_ROTATE_EXIT", "75")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let why = format!(
        "eb-keep-logs rotate exited 75: another rotate holds {r}/logs/.eb-keep-logs-rotate.lock, and this one changed nothing; the rotation is left to it"
    );
    let res = o.result.unwrap();
    let logs = result_phase(&res, "logs");
    assert_eq!(logs["status"], "skipped");
    assert_eq!(logs["exit_code"], 75);
    assert_eq!(logs["note"], why);
    assert_eq!(res["exit_code"], 0);
    assert!(
        o.stderr
            .contains(&format!("INFO [logs] cpu: rotation skipped: {why}\n")),
        "{}",
        o.stderr
    );
    assert!(!o.stderr.contains("ERROR"), "{}", o.stderr);
}

#[test]
fn a_rotate_that_exits_otherwise_fails_the_run() {
    for code in [1, 2] {
        let env = setup(ROTATE);
        write_exec(&env.stubs.join("eb-keep-logs"), &keep_logs(ROTATE_EXITS));
        let o = go(&env, LIST, &[("STUB_ROTATE_EXIT", &code.to_string())]);
        assert_eq!(o.code, 1, "{code}: {}", o.stderr);
        let msg = format!("eb-keep-logs rotate exited {code}");
        let logs = result_phase(o.result.as_ref().unwrap(), "logs").clone();
        assert_eq!(logs["status"], "failed", "{code}");
        assert_eq!(logs["exit_code"], code, "{code}");
        assert_eq!(logs["note"], msg, "{code}");
        assert!(
            o.stderr.contains(&format!("ERROR [logs] cpu: {msg}\n")),
            "{code}: {}",
            o.stderr
        );
    }
}

/// The run holds .eb-pipeline-rotate.lock alone while its rotate runs, and
/// every run under the log root that starts meanwhile waits for it, so the
/// rotate gives up at once on another rotate's lock.
#[test]
fn a_run_leaves_its_rotation_at_once_to_a_rotate_that_holds_the_tree() {
    let env = setup(ROTATE);
    write_exec(&env.stubs.join("eb-keep-logs"), &keep_logs(ROTATE_LOCKS));
    std::fs::create_dir(env.dir.path().join("logs")).unwrap();
    let r = env.dir.path().display().to_string();
    let rotating = hold_lock(
        &env.dir.path().join("logs/.eb-keep-logs-rotate.lock"),
        false,
    );
    let child = driver(&env, LIST, &[], &[]);
    let o = finish(&env, child);
    drop(rotating);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        rotations(&env),
        [format!(
            "rotate {r}/logs --compress-after 3 --lock-timeout 0"
        )]
    );
    let logs = result_phase(o.result.as_ref().unwrap(), "logs");
    assert_eq!(logs["status"], "skipped");
    assert_eq!(logs["exit_code"], 75);
}

/// eb-keep-logs 0.2.1 refuses `--lock-timeout` with exit 2, and the builds
/// that take the option print the same version: `--help` tells them apart.
#[test]
fn an_eb_keep_logs_whose_help_lacks_lock_timeout_rotates_without_it() {
    let env = setup(ROTATE);
    let r = env.dir.path().display().to_string();
    let s = env.stubs.display().to_string();
    let o = go(&env, LIST, &[("STUB_KEEP_LOGS_HELP", "none")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        rotations(&env),
        [format!("rotate {r}/logs --compress-after 3")]
    );
    let why = format!(
        "no --lock-timeout for eb-keep-logs rotate: `{s}/eb-keep-logs --help` does not list it, as in eb-keep-logs 0.2.1, which takes no lock of its own"
    );
    let logs = result_phase(o.result.as_ref().unwrap(), "logs");
    assert_eq!(logs["status"], "ok");
    assert_eq!(logs["note"], why);
    assert!(
        o.stderr.contains(&format!("INFO [logs] cpu: {why}\n")),
        "{}",
        o.stderr
    );
    assert_eq!(calls(&env, "keeplogs.help"), ["UTC"]);
}

#[test]
fn a_help_that_fails_leaves_lock_timeout_out() {
    let env = setup(ROTATE);
    let r = env.dir.path().display().to_string();
    let s = env.stubs.display().to_string();
    let o = go(&env, LIST, &[("STUB_KEEP_LOGS_HELP", "fail")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        rotations(&env),
        [format!("rotate {r}/logs --compress-after 3")]
    );
    let logs = result_phase(o.result.as_ref().unwrap(), "logs");
    assert_eq!(logs["status"], "ok");
    assert_eq!(
        logs["note"],
        format!("no --lock-timeout for eb-keep-logs rotate: `{s}/eb-keep-logs --help` exited 1")
    );
}

/// Put `frag` straight after the `cpu` target's name.
fn with_cpu_target(env: &Env, frag: &str) {
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("name = \"cpu\"", &format!("name = \"cpu\"\n{frag}"));
    std::fs::write(&env.site, text).unwrap();
}

fn file_text(env: &Env, name: &str) -> String {
    std::fs::read_to_string(env.dir.path().join(name)).unwrap_or_default()
}

#[test]
fn selection_filters_lines_and_records_them_apart_from_failures() {
    let env = setup("");
    with_cpu_target(
        &env,
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"cpu\"\nstrip = true\nwhen_absent = \"none\"\n",
    );
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --only-targets=cpu,x --rebuild\nBar-2.0-foss-2025a.eb --only-targets=x\nBaz-3.0-foss-2025a.eb\n",
        &[],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "eb.calls");
    assert_eq!(c.len(), 1, "{c:?}");
    assert!(c[0].starts_with("Foo-1.0-foss-2025a.eb --rebuild"), "{c:?}");
    assert!(!c[0].contains("--only-targets"), "{c:?}");
    let r = o.result.unwrap();
    assert_eq!(r["counts"]["success"], 1);
    assert!(r["counts"].get("failed").is_none());
    let d = r["deselected"].as_array().unwrap();
    assert_eq!(d.len(), 2);
    assert_eq!(d[0]["easyconfig"], "Bar-2.0-foss-2025a.eb");
    assert_eq!(d[1]["easyconfig"], "Baz-3.0-foss-2025a.eb");
    assert_eq!(r["lines"].as_array().unwrap().len(), 1);
}

#[test]
fn selected_list_feeds_the_shard_planner() {
    let env = setup(&format!(
        "[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n{ADMISSION}"
    ));
    with_cpu_target(
        &env,
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"cpu\"\nstrip = true\nwhen_absent = \"none\"\n",
    );
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --only-targets=cpu,x --rebuild\nBar-2.0-foss-2025a.eb --only-targets=x\nBaz-3.0-foss-2025a.eb --only-targets=cpu\nQux-1.0-foss-2025a.eb\n",
        &[("STUB_SHARD", "fromlist")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    // the planner read the selected file, stripped, in original order
    assert_eq!(
        file_text(&env, "shard.listtext"),
        "Foo-1.0-foss-2025a.eb --rebuild\nBaz-3.0-foss-2025a.eb\n"
    );
    let path = file_text(&env, "shard.listpath");
    assert!(path.trim().ends_with("/selected-cpu.list"), "{path}");
    assert!(path.contains("/logs/"), "{path}");
    let on_disk = std::fs::read_to_string(path.trim()).unwrap();
    assert_eq!(on_disk, file_text(&env, "shard.listtext"));
    let built: Vec<String> = calls(&env, "eb.calls");
    assert_eq!(built.len(), 2, "{built:?}");
    let r = o.result.unwrap();
    assert_eq!(r["sharded"], true);
    assert_eq!(r["counts"]["success"], 2);
    let d = r["deselected"].as_array().unwrap();
    assert_eq!(d.len(), 2);
    assert_eq!(d[0]["easyconfig"], "Bar-2.0-foss-2025a.eb");
}

#[test]
fn selected_list_atomically_replaces_prior_materialization() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    with_cpu_target(
        &env,
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"cpu\"\nstrip = true\nwhen_absent = \"none\"\n",
    );
    let selected = env
        .dir
        .path()
        .join("logs/20260101_000000/cpu/selected-cpu.list");
    std::fs::create_dir_all(selected.parent().unwrap()).unwrap();
    std::fs::write(&selected, "stale partial bytes\n").unwrap();
    let old_inode = std::fs::metadata(&selected).unwrap().ino();

    let output = go(
        &env,
        "Foo-1.0-foss-2025a.eb --only-targets=cpu --rebuild\n",
        &[("STUB_SHARD", "fromlist")],
    );
    assert_eq!(output.code, 0, "{}", output.stderr);
    assert_eq!(
        std::fs::read_to_string(&selected).unwrap(),
        "Foo-1.0-foss-2025a.eb --rebuild\n"
    );
    assert_ne!(std::fs::metadata(&selected).unwrap().ino(), old_inode);
}

#[test]
fn run_can_reuse_a_saved_shard_plan() {
    let env = setup(&format!(
        "[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n{ADMISSION}"
    ));
    let plan = env.dir.path().join("saved-shards");
    std::fs::create_dir(&plan).unwrap();
    std::fs::write(
        plan.join("plan.json"),
        r#"{"prelude":{"file":null},"shards":[{"name":"saved-01","file":"saved-01.list","inode_footprint":111},{"name":"saved-02","file":"saved-02.list","inode_footprint":222}]}"#,
    )
    .unwrap();
    std::fs::write(plan.join("saved-01.list"), "Foo-1.0-foss-2025a.eb\n").unwrap();
    std::fs::write(plan.join("saved-02.list"), "Bar-2.0-foss-2025a.eb\n").unwrap();

    let o = finish(
        &env,
        driver(&env, LIST, &[], &["--shard-plan", plan.to_str().unwrap()]),
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let stack = calls(&env, "eb-stack.calls");
    assert!(
        stack.iter().all(|line| !line.starts_with("shard ")),
        "{stack:?}"
    );
    assert_eq!(
        stack
            .iter()
            .filter(|line| line.starts_with("admit "))
            .count(),
        2
    );
    assert_eq!(
        calls(&env, "eb.calls"),
        [
            "Foo-1.0-foss-2025a.eb --tmp-logdir=".to_string()
                + &env
                    .dir
                    .path()
                    .join("logs/20260101_000000/cpu/easybuild-logs/Foo-1.0-foss-2025a")
                    .display()
                    .to_string(),
            "Bar-2.0-foss-2025a.eb --tmp-logdir=".to_string()
                + &env
                    .dir
                    .path()
                    .join("logs/20260101_000000/cpu/easybuild-logs/Bar-2.0-foss-2025a")
                    .display()
                    .to_string(),
        ]
    );
    assert_eq!(o.result.unwrap()["sharded"], true);
}

#[test]
fn dry_run_and_plan_out_use_the_saved_shard_units() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let saved = env.dir.path().join("saved-shards");
    std::fs::create_dir(&saved).unwrap();
    std::fs::write(
        saved.join("plan.json"),
        r#"{"shards":[{"name":"saved-01","file":"saved-01.list","inode_footprint":111}]}"#,
    )
    .unwrap();
    std::fs::write(saved.join("saved-01.list"), "Foo-1.0-foss-2025a.eb\n").unwrap();
    let plan_out = env.dir.path().join("run-plan.json");

    let output = finish(
        &env,
        driver(
            &env,
            LIST,
            &[],
            &[
                "--shard-plan",
                saved.to_str().unwrap(),
                "--plan-out",
                plan_out.to_str().unwrap(),
                "--dry-run",
            ],
        ),
    );
    assert_eq!(output.code, 0, "{}", output.stderr);
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(stdout.contains("Foo-1.0-foss-2025a.eb"), "{stdout}");
    assert!(!stdout.contains("Bar-2.0-foss-2025a.eb"), "{stdout}");
    assert!(!stdout.contains("stack shard"), "{stdout}");
    let plan: Value = serde_json::from_str(&std::fs::read_to_string(plan_out).unwrap()).unwrap();
    let build = plan["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|phase| phase["name"] == "build")
        .unwrap();
    let builds = build["commands"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|command| {
            command["name"]
                .as_str()
                .is_some_and(|name| name.starts_with("build:"))
        })
        .count();
    assert_eq!(builds, 1, "{build}");
}

#[test]
fn selected_list_keeps_the_option_without_strip() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    with_cpu_target(
        &env,
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"cpu\"\nwhen_absent = \"all\"\n",
    );
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --only-targets=cpu\nBar-2.0-foss-2025a.eb --only-targets=x\nBaz-3.0-foss-2025a.eb\n",
        &[("STUB_SHARD", "fromlist")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        file_text(&env, "shard.listtext"),
        "Foo-1.0-foss-2025a.eb --only-targets=cpu\nBaz-3.0-foss-2025a.eb\n"
    );
}

#[test]
fn an_easystack_reaches_the_shard_planner_as_build_list_lines() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let easystack = std::fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/eb-stack/stack-easystack.yml"),
    )
    .unwrap();
    let c = driver_named(
        &env,
        "stack.yml",
        &easystack,
        &[("STUB_SHARD", "fromlist")],
        &[],
    );
    let o = finish(&env, c);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let lines = "Autoconf-2.72-GCCcore-15.2.0.eb\nM4-1.4.20-GCCcore-15.2.0.eb\nPerl-5.42.0-GCCcore-15.2.0.eb\npigz-2.8-GCCcore-15.2.0.eb --rebuild\n";
    assert_eq!(file_text(&env, "shard.listtext"), lines);
    let path = file_text(&env, "shard.listpath");
    assert!(
        path.trim()
            .ends_with("/logs/20260101_000000/cpu/easystack-cpu.list"),
        "{path}"
    );
    let mut built: Vec<String> = calls(&env, "eb.calls")
        .iter()
        .map(|c| c.split(" --tmp-logdir=").next().unwrap().to_string())
        .collect();
    built.sort();
    assert_eq!(
        built,
        [
            "Autoconf-2.72-GCCcore-15.2.0.eb",
            "M4-1.4.20-GCCcore-15.2.0.eb",
            "Perl-5.42.0-GCCcore-15.2.0.eb",
            "pigz-2.8-GCCcore-15.2.0.eb --rebuild",
        ]
    );
}

/// A stand-in for srun that drops its options and runs the command as the
/// job STUB_JOB_ID, 4242 unless set, of STUB_JOB_USER, alice unless set.
const SRUN: &str = r#"#!/bin/sh
while [ $# -gt 0 ]; do case $1 in -*) shift ;; *) break ;; esac; done
SLURM_JOB_ID=${STUB_JOB_ID:-4242} SLURM_JOB_USER=${STUB_JOB_USER-alice} exec "$@"
"#;

/// Make the site of `env` start each command through the stand-in srun,
/// with `tmp` and `build_path` in the job's directory under `local/`.
fn with_job_dirs(env: &Env) -> PathBuf {
    let srun = env.stubs.join("srun");
    write_exec(&srun, SRUN);
    let r = env.dir.path().display();
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace(
            "kind = \"local\"",
            &format!("kind = \"slurm\"\nlaunch = \"{}\"", srun.display()),
        )
        .replace(
            &format!("tmp = \"{r}/tmp\""),
            &format!("job_dir = \"{r}/local/{{user}}.{{job}}\"\ntmp = \"{{job_dir}}/tmp\""),
        )
        .replace(
            &format!("build_path = \"{r}/build\""),
            "build_path = \"{job_dir}/build\"",
        );
    std::fs::write(&env.site, text).unwrap();
    env.dir.path().join("local")
}

#[test]
fn each_job_builds_in_its_own_directory() {
    let env = setup("");
    let local = with_job_dirs(&env);
    // The job's user is the one Slurm names.
    for (stem, owner) in [("Foo-1.0-foss-2025a", "alice")] {
        let dir = local.join(format!("{owner}.4242"));
        std::fs::create_dir_all(&dir).unwrap();
        let o = go(&env, &format!("{stem}.eb\n"), &[]);
        assert_eq!(o.code, 0, "{}", o.stderr);
        let e = file_text(&env, &format!("env.build.{stem}"));
        let d = dir.display();
        for want in [
            format!("EASYBUILD_BUILDPATH={d}/build"),
            format!("EASYBUILD_TMPDIR={d}/tmp"),
            format!("EB_PIPELINE_JOB_DIR={d}"),
        ] {
            assert!(e.lines().any(|l| l == want), "{want} not in\n{e}");
        }
    }

    // Without SLURM_JOB_USER no user database is read in its place: the
    // job starts no command.
    let o = go(&env, "Baz-3.0-foss-2025a.eb\n", &[("STUB_JOB_USER", "")]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(file_text(&env, "env.build.Baz-3.0-foss-2025a").is_empty());
    let log = file_text(
        &env,
        "logs/20260101_000000/cpu/Baz-3.0-foss-2025a.stdout.log",
    );
    let want = "eb-pipeline: filesystems.job_dir names {user}, and SLURM_JOB_USER does not give the user of job 4242";
    assert!(log.lines().any(|l| l == want), "{want} not in\n{log}");

    // A job without its directory starts no command.
    let o = go(&env, "Bar-2.0-foss-2025a.eb\n", &[("STUB_JOB_ID", "4343")]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(file_text(&env, "env.build.Bar-2.0-foss-2025a").is_empty());
    let log = file_text(
        &env,
        "logs/20260101_000000/cpu/Bar-2.0-foss-2025a.stdout.log",
    );
    let want = format!(
        "eb-pipeline: job 4343 has no directory {}/alice.4343 that it can write to, which filesystems.job_dir names",
        local.display()
    );
    assert!(log.lines().any(|l| l == want), "{want} not in\n{log}");
}

#[test]
fn no_selection_shards_the_list_as_given() {
    let env = setup("[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let path = file_text(&env, "shard.listpath");
    assert!(path.trim().ends_with("/list.txt"), "{path}");
    assert!(!path.contains("selected-"), "{path}");
}

#[test]
fn empty_selection_skips_the_shard_planner() {
    let env = setup(&format!(
        "[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n{ADMISSION}"
    ));
    with_cpu_target(
        &env,
        "[targets.select]\noption = \"--only-targets\"\nvalue = \"cpu\"\nwhen_absent = \"none\"\n",
    );
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(calls(&env, "eb.calls").is_empty());
    assert!(calls(&env, "eb-stack.calls")
        .iter()
        .all(|l| !l.starts_with("admit") && !l.starts_with("shard")));
    let r = o.result.unwrap();
    assert_eq!(r["deselected"].as_array().unwrap().len(), 2);
}

const ROUTE_SITE: &str = r#"[targets.route]
kind = "command"
command = "{R}/route --label x"
args = ["--runtime", "{runtime_root}", "--rw", "{shares_rw}", "--tag", "{target}-{phase}"]
runtime_root = "{R}/rt"
shares_rw = ["{phase_dir}"]
receipt_digest_env = "STUB_DIGEST"
{PHASES}
[targets.route.env]
ROUTE_MARK = "{phase_dir}"
"#;

fn route_env(env: &Env, phases: &str) {
    let r = env.stubs.display().to_string();
    let frag = ROUTE_SITE.replace("{R}", &r).replace("{PHASES}", phases);
    with_cpu_target(env, &frag);
    let text = std::fs::read_to_string(&env.site).unwrap()
        + "\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n[sources]\n";
    std::fs::write(&env.site, text).unwrap();
}

#[test]
fn route_wraps_cpu_units_with_args_env_and_digest() {
    let env = setup("");
    route_env(&env, "");
    let o = go(
        &env,
        LIST,
        &[("STUB_SHARD", "cpu"), ("STUB_DIGEST", "abc123")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    // default phases: the CPU unit's build goes through the route; fetches do not
    let rc = calls(&env, "route.calls");
    assert_eq!(rc.len(), 1, "{rc:?}");
    let log = format!(
        "{}/logs/20260101_000000/cpu/build",
        env.dir.path().display()
    );
    assert!(
        rc[0].contains(&format!(
            "--label x --runtime {}/rt --rw {log} --tag cpu-build -- eb Pre-1.0-foss-2025a.eb",
            env.stubs.display()
        )),
        "{rc:?}"
    );
    let e = file_text(&env, "env.build.Pre-1.0-foss-2025a");
    assert!(e.contains("EB_PIPELINE_ROUTE_RECEIPT_DIGEST=abc123"), "{e}");
    assert!(e.contains(&format!("ROUTE_MARK={log}")), "{e}");
    // the directory named by {phase_dir} exists before the command starts
    assert!(std::path::Path::new(&log).is_dir());
    // other units are not routed
    let e = file_text(&env, "env.build.Foo-1.0-foss-2025a");
    assert!(!e.contains("ROUTE_MARK"), "{e}");
}

#[test]
fn route_phases_add_the_sources_phase() {
    let env = setup("");
    route_env(&env, "phases = [\"build\", \"sources\"]");
    let o = go(
        &env,
        LIST,
        &[("STUB_SHARD", "cpu"), ("STUB_DIGEST", "abc123")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let rc = calls(&env, "route.calls");
    assert_eq!(rc.len(), 3, "{rc:?}");
    assert!(
        rc[0].contains("--tag cpu-sources -- eb Pre-1.0-foss-2025a.eb --robot")
            && rc[0].ends_with("--missing-modules"),
        "{rc:?}"
    );
    assert!(
        rc[1].contains("--tag cpu-sources -- eb Pre-1.0-foss-2025a.eb --fetch"),
        "{rc:?}"
    );
    assert!(rc[2].contains("--tag cpu-build"), "{rc:?}");
}

#[test]
fn missing_receipt_digest_refuses_before_any_build() {
    for v in [None, Some("")] {
        let env = setup("");
        route_env(&env, "");
        let vars: Vec<(&str, &str)> = [("STUB_SHARD", "cpu")]
            .into_iter()
            .chain(v.map(|x| ("STUB_DIGEST", x)))
            .collect();
        let o = go(&env, LIST, &vars);
        assert_eq!(o.code, 78, "{}", o.stderr);
        assert!(calls(&env, "eb.calls").is_empty());
    }
    // a run without a CPU-role unit needs no digest
    let env = setup("");
    route_env(&env, "");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(calls(&env, "route.calls").is_empty());
}

#[test]
fn hardware_class_and_fetch_profile_reach_the_commands() {
    let env = setup("");
    with_cpu_target(
        &env,
        "[targets.hardware]\nvendor_id = \"v\"\nmodel = 2\n[targets.cpu_hardware]\nvendor_id = \"w\"\nmodel = 4\n[targets.fetch_profile]\nmirror = \"m\"\n",
    );
    let text = std::fs::read_to_string(&env.site).unwrap()
        + "\n[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\n[sources]\n";
    std::fs::write(&env.site, text).unwrap();
    let o = go(&env, LIST, &[("STUB_SHARD", "cpu")]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let pre = file_text(&env, "env.fetch.Pre-1.0-foss-2025a");
    assert!(pre.contains("EB_PIPELINE_HW_MODEL=4"), "{pre}");
    assert!(
        pre.contains("EB_PIPELINE_FETCH_PROFILE={\"mirror\":\"m\"}"),
        "{pre}"
    );
    let foo = file_text(&env, "env.build.Foo-1.0-foss-2025a");
    assert!(foo.contains("EB_PIPELINE_HW_MODEL=2"), "{foo}");
    assert!(foo.contains("EB_PIPELINE_HW_VENDOR_ID=v"), "{foo}");
    assert!(!foo.contains("FETCH_PROFILE"), "{foo}");
}

#[test]
fn split_install_vars_reach_the_build() {
    let env = setup("");
    let text = std::fs::read_to_string(&env.site).unwrap().replace(
        "install_root =",
        "export_install_vars = \"split\"\nread_only_installdir = true\nread_only_installdir_value = \"True\"\ninstall_root =",
    );
    std::fs::write(&env.site, text).unwrap();
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    let e = file_text(&env, "env.build.Foo-1.0-foss-2025a");
    let r = env.dir.path().display();
    assert!(
        e.contains(&format!(
            "EASYBUILD_INSTALLPATH_SOFTWARE={r}/install/software"
        )),
        "{e}"
    );
    assert!(
        e.contains(&format!(
            "EASYBUILD_INSTALLPATH_MODULES={r}/install/modules"
        )),
        "{e}"
    );
    assert!(!e.contains("EASYBUILD_INSTALLPATH="), "{e}");
    assert!(e.contains("EASYBUILD_READ_ONLY_INSTALLDIR=True"), "{e}");
}

/// A command of a run that runs eb-pipeline without `--site`, from another
/// directory, reads the site file of the run: a relative `--site` reaches it
/// as an absolute EB_PIPELINE_SITE, and the site name as EB_PIPELINE_SITE_NAME.
#[test]
fn a_command_that_runs_eb_pipeline_reads_the_site_file_of_the_run() {
    let env = setup("");
    let root = env.dir.path();
    std::fs::write(root.join("list.txt"), "Foo-1.0-foss-2025a.eb\n").unwrap();
    let path = format!(
        "{}:{}",
        env.stubs.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
    c.current_dir(root)
        .args(["run", "--site", "site.toml", "--list", "list.txt"])
        .args(["--target", "cpu", "--build-type", "production"])
        .args(["--log-stamp", "20260101_000000"])
        .env("PATH", path)
        .env("STUB_DIR", root)
        .env("STUB_EB_PIPELINE", env!("CARGO_BIN_EXE_eb-pipeline"))
        .env_remove("EB_PIPELINE_SITE")
        .env_remove("EB_PIPELINE_SITE_NAME")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let child = c.spawn().unwrap();
    let o = child.wait_with_output().unwrap();
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    let e = file_text(&env, "env.build.Foo-1.0-foss-2025a");
    let site_file = root.canonicalize().unwrap().join("site.toml");
    assert!(
        e.lines()
            .any(|l| l == format!("EB_PIPELINE_SITE={}", site_file.display())),
        "{e}"
    );
    assert!(e.lines().any(|l| l == "EB_PIPELINE_SITE_NAME=t"), "{e}");
    assert_eq!(file_text(&env, "targets.Foo-1.0-foss-2025a"), "cpu\n");
}

/// The module wrapper gives each name of `modules.init` to `module load` as
/// written: a name with a `*` is not matched against the files it would name.
#[test]
fn the_module_wrapper_loads_each_name_as_written() {
    let env = setup("");
    let root = env.dir.path();
    let r = root.display().to_string();
    std::fs::create_dir(root.join("mods")).unwrap();
    std::fs::write(root.join("mods/Example-1.0.lua"), "").unwrap();
    let pattern = format!("{r}/mods/Example*");
    with_modules(&env, "", &[pattern.as_str(), "Other/2.0"]);
    let o = go(&env, "Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        calls(&env, "module.calls"),
        [
            "purge".to_string(),
            format!("load {r}/mods/Example*"),
            "load Other/2.0".to_string()
        ]
    );
    assert_eq!(calls(&env, "eb.calls").len(), 1);
}

#[test]
fn installed_modules_dirs_come_from_the_environment_at_run_time() {
    let site = "[shards]\ncount = 2\neasyconfigs = [\"/opt/ec\"]\ninstalled_modules_dirs = [\"@ROOT@/m\"]\ninstalled_modules_dirs_from_env = [\"STUB_MODS\", \"STUB_MODS2\"]\n";
    let env = setup(site);
    let r = rooted(&env);
    for d in ["m", "a/x", "a/y"] {
        std::fs::create_dir_all(format!("{r}/{d}")).unwrap();
    }
    let mods = format!("{r}/a/x:{r}/a/y");
    let o = go(
        &env,
        LIST,
        &[("STUB_MODS", mods.as_str()), ("STUB_MODS2", "")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "eb-stack.calls");
    assert!(
        c[0].contains(&format!(
            "--installed-modules-dir {r}/m --installed-modules-dir {r}/a/x --installed-modules-dir {r}/a/y"
        )),
        "{c:?}"
    );
    assert!(!c[0].contains("STUB_MODS"), "{c:?}");
    // an unset variable refuses before any work
    let env = setup(site);
    rooted(&env);
    let o = go(&env, LIST, &[("STUB_MODS", "/a/x")]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(calls(&env, "eb-stack.calls").is_empty());
    assert!(calls(&env, "eb.calls").is_empty());
}

#[test]
fn shard_robot_paths_come_from_the_environment_at_run_time() {
    let site = "[shards]\ncount = 2\neasyconfigs_from_env = [\"STUB_ROBOT_REVERSED\"]\neasyconfigs_repo = \"/opt/easyconfigs.git\"\nbuild_robot_paths_from_env = [\"STUB_ROBOT\"]\n";
    let env = setup(site);
    rooted(&env);
    let o = go(
        &env,
        LIST,
        &[
            ("STUB_ROBOT_REVERSED", "/opt/site:/opt/upstream"),
            ("STUB_ROBOT", "/opt/upstream:/opt/site"),
        ],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let c = calls(&env, "eb-stack.calls");
    assert!(
        c[0].contains("--easyconfigs /opt/site --easyconfigs /opt/upstream --easyconfigs-repo /opt/easyconfigs.git --materialize --build-robot-path /opt/upstream --build-robot-path /opt/site"),
        "{c:?}"
    );
    // an unset variable refuses before any work
    let env = setup(site);
    rooted(&env);
    let o = go(&env, LIST, &[("STUB_ROBOT_REVERSED", "/opt/site")]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("shards.build_robot_paths_from_env: STUB_ROBOT is unset"),
        "{}",
        o.stderr
    );
    assert!(calls(&env, "eb-stack.calls").is_empty());
}

const CHECK: &str = r#"#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/check.calls"
env | grep '^EB_PIPELINE_CHECK_' | sort > "$D/check.env"
if [ -n "${STUB_CHECK_SLEEP:-}" ]; then
  echo started > "$D/check.started"
  [ -n "${STUB_READY_FIFO:-}" ] && printf x > "$STUB_READY_FIFO"
  i=0
  while [ -d "$D" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
fi
exit "${STUB_CHECK_CODE:-0}"
"#;

const CACHE_STUB: &str = "#!/bin/sh\necho called >> \"${STUB_DIR:?}/cache.calls\"\nexit 0\n";

/// A site whose check command is the stub, with `CHECKBIN` replaced.
fn with_check(extra: &str) -> Env {
    let env = setup(extra);
    let bin = env.stubs.join("check");
    write_exec(&bin, CHECK);
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("CHECKBIN", &bin.display().to_string());
    std::fs::write(&env.site, text).unwrap();
    env
}

fn phase_status(r: &Value, name: &str) -> String {
    r["phases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == name)
        .unwrap()["status"]
        .as_str()
        .unwrap()
        .to_string()
}

#[test]
fn a_clean_build_runs_the_check_command() {
    let env = with_check("[checks]\ncommand = \"CHECKBIN -c /opt/checks\"\n");
    let o = go(&env, LIST, &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(
        calls(&env, "check.calls"),
        vec!["-c /opt/checks".to_string()]
    );
    let r = o.result.unwrap();
    assert_eq!(phase_status(&r, "checks"), "ok");
    let recorded = std::fs::read_to_string(env.dir.path().join("check.env")).unwrap();
    assert!(
        recorded.contains("EB_PIPELINE_CHECK_STAGED=0\n"),
        "{recorded}"
    );
    assert!(
        recorded.contains("EB_PIPELINE_CHECK_RUN_ID=r1\n"),
        "{recorded}"
    );
    assert!(
        recorded.contains("EB_PIPELINE_CHECK_SOFTWARE="),
        "{recorded}"
    );
    assert!(
        recorded.contains("EB_PIPELINE_CHECK_MODULES="),
        "{recorded}"
    );
}

/// `exec cache` with the site's cache command, on target `target`.
fn exec_cache(env: &Env, target: &str) -> std::process::Output {
    let path = format!(
        "{}:{}",
        env.stubs.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["exec", "cache", "--site"])
        .arg(&env.site)
        .args(["--target", target, "--build-type", "production"])
        .args(["--run-id", "r1-reconcile", "--log"])
        .arg(env.dir.path().join("reconcile.log"))
        .env("PATH", path)
        .env("STUB_DIR", env.dir.path())
        .stdin(Stdio::null())
        .output()
        .unwrap()
}

#[test]
fn exec_cache_runs_the_cache_command_as_a_run_does() {
    let env = setup(
        "[caches]\ncommand = \"CACHEBIN\"\n[[caches.targets]]\ntarget = \"cpu\"\nconfig = \"/opt/c\"\n",
    );
    let cache = env.stubs.join("cache");
    write_exec(
        &cache,
        "#!/bin/sh\necho \"$EB_PIPELINE_CACHE_CONFIG $EB_PIPELINE_RUN_ID $EB_PIPELINE_TARGET\" >> \"${STUB_DIR:?}/cache.calls\"\necho cache-output\n",
    );
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("CACHEBIN", &cache.display().to_string());
    std::fs::write(&env.site, text).unwrap();
    let o = exec_cache(&env, "cpu");
    let stderr = String::from_utf8_lossy(&o.stderr);
    assert_eq!(o.status.code(), Some(0), "{stderr}");
    assert_eq!(
        calls(&env, "cache.calls"),
        vec!["/opt/c r1-reconcile cpu".to_string()]
    );
    let log = std::fs::read_to_string(env.dir.path().join("reconcile.log")).unwrap();
    assert!(log.contains("cache-output"), "{log}");

    write_exec(&cache, "#!/bin/sh\nexit 4\n");
    let o = exec_cache(&env, "cpu");
    assert_eq!(o.status.code(), Some(4));
    assert!(String::from_utf8_lossy(&o.stderr).contains("cache command exited 4"));
}

#[test]
fn exec_cache_without_a_cache_entry_runs_nothing() {
    let env = setup("");
    let o = exec_cache(&env, "cpu");
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    assert!(!env.dir.path().join("reconcile.log").exists());
}

#[test]
fn a_failed_check_fails_the_run_and_skips_caches() {
    let env = with_check(
        "[checks]\ncommand = \"CHECKBIN\"\n[caches]\ncommand = \"CACHEBIN\"\n[[caches.targets]]\ntarget = \"cpu\"\nconfig = \"/opt/c\"\n",
    );
    let cache = env.stubs.join("cache");
    write_exec(&cache, CACHE_STUB);
    let text = std::fs::read_to_string(&env.site)
        .unwrap()
        .replace("CACHEBIN", &cache.display().to_string());
    std::fs::write(&env.site, text).unwrap();
    let o = go(&env, LIST, &[("STUB_CHECK_CODE", "7")]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(calls(&env, "cache.calls").is_empty());
    let r = o.result.unwrap();
    assert_eq!(phase_status(&r, "checks"), "failed");
    assert_eq!(
        r["phases"]
            .as_array()
            .unwrap()
            .iter()
            .find(|p| p["name"] == "checks")
            .unwrap()["exit_code"],
        7
    );
    assert_eq!(phase_status(&r, "caches"), "skipped");
}

#[test]
fn sigterm_during_the_check_command_records_the_phase_once() {
    let env = with_check("[checks]\ncommand = \"CHECKBIN\"\n");
    let ready = common::ReadyFifo::open(&env.dir.path().join("ready.fifo"));
    let mut child = driver(
        &env,
        LIST,
        &[("STUB_CHECK_SLEEP", "1"), ("STUB_READY_FIFO", ready.path())],
        &[],
    );
    ready.wait();
    // SAFETY: the pid is the driver child this test started.
    unsafe {
        libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
    }
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(143));
    let r: Value =
        serde_json::from_str(&std::fs::read_to_string(env.dir.path().join("result.json")).unwrap())
            .unwrap();
    assert_eq!(r["exit_code"], 143);
    assert_eq!(r["interrupted_by"], "SIGTERM");
    let checks: Vec<&Value> = r["phases"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|p| p["name"] == "checks")
        .collect();
    assert_eq!(checks.len(), 1, "{checks:?}");
    assert_eq!(checks[0]["status"], "interrupted");
}

#[test]
fn a_failed_build_does_not_run_the_check() {
    let env = with_check("[checks]\ncommand = \"CHECKBIN\"\n");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\n",
        &[("STUB_EB_FAIL", "Foo-1.0-foss-2025a")],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert!(calls(&env, "check.calls").is_empty());
    assert_eq!(phase_status(&o.result.unwrap(), "checks"), "skipped");
}

#[test]
fn staged_checks_run_only_after_a_staged_rebuild() {
    let env = with_check(
        "[rebuild]\nstaged = true\n[checks]\ncommand = \"CHECKBIN\"\nwhen = \"staged\"\n",
    );
    let o = go(&env, "Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert!(calls(&env, "check.calls").is_empty());
    assert_eq!(phase_status(&o.result.unwrap(), "checks"), "not configured");

    install_module(&env, "Foo/1.0-foss-2025a.lua");
    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "staged.calls").len(), 1);
    assert_eq!(calls(&env, "check.calls").len(), 1);
    let recorded = std::fs::read_to_string(env.dir.path().join("check.env")).unwrap();
    assert!(
        recorded.contains("EB_PIPELINE_CHECK_STAGED=1\n"),
        "{recorded}"
    );
}

/// Add a `[licences]` table whose `apply` is a stub that records what it was
/// told, one line per call, and exits STUB_APPLY_CODE.
fn with_licences(env: &Env) {
    let apply = env.stubs.join("licence-apply");
    write_exec(
        &apply,
        r#"#!/bin/sh
echo "${EB_PIPELINE_EASYCONFIG} status=${EB_PIPELINE_LINE_STATUS} exit=${EB_PIPELINE_LINE_EXIT} group=${EB_PIPELINE_LICENCE_GROUP:-none} options=${EB_PIPELINE_LINE_OPTIONS}" >> "$STUB_DIR/apply.calls"
exit "${STUB_APPLY_CODE:-0}"
"#,
    );
    let text = std::fs::read_to_string(&env.site).unwrap();
    let licences = format!(
        "[licences]\napply = \"{}\"\nexempt = [\"Exempt\"]\n[licences.groups]\nVASP6 = \"vasp6\"\n[licences.below_version]\nVASP6 = \"6.6.0\"\n[licences.required]\nsoftware = [\"VASP6\", \"Exempt\"]\n",
        apply.display()
    );
    std::fs::write(&env.site, format!("{text}\n{licences}")).unwrap();
}

#[test]
fn licence_apply_runs_after_every_licensed_line_whatever_its_result() {
    let env = setup("");
    with_licences(&env);
    let o = go(
        &env,
        "VASP6-6.5.1-foss-2025a.eb --try-amend=x\nVASP6-6.6.1-foss-2025a.eb\nExempt-1.0.eb\nFoo-1.0-foss-2025a.eb\n",
        &[("STUB_EB_FAIL", "VASP6-6.6.1-foss-2025a")],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    assert_eq!(
        calls(&env, "apply.calls"),
        [
            "VASP6-6.5.1-foss-2025a.eb status=success exit=0 group=vasp6 options=--try-amend=x",
            "VASP6-6.6.1-foss-2025a.eb status=failed exit=1 group=none options=",
            "Exempt-1.0.eb status=success exit=0 group=none options=",
        ],
        "the unlicensed Foo gets no call; the failed line still does"
    );
    let r = o.result.unwrap();
    let lines = r["lines"].as_array().unwrap();
    assert_eq!(lines[0]["status"], "success");
    assert_eq!(lines[1]["status"], "failed");
    assert_eq!(lines[3]["status"], "success");
}

#[test]
fn a_licence_apply_that_fails_fails_its_line() {
    let env = setup("");
    with_licences(&env);
    let o = go(
        &env,
        "VASP6-6.5.1-foss-2025a.eb\nFoo-1.0-foss-2025a.eb\n",
        &[("STUB_APPLY_CODE", "3")],
    );
    assert_eq!(o.code, 1, "{}", o.stderr);
    let r = o.result.unwrap();
    let lines = r["lines"].as_array().unwrap();
    assert_eq!(lines[0]["status"], "failed");
    assert_eq!(lines[0]["exit_code"], 0, "the build itself succeeded");
    assert!(
        lines[0]["note"]
            .as_str()
            .unwrap()
            .contains("licences.apply exited 3"),
        "{:?}",
        lines[0]["note"]
    );
    assert_eq!(lines[1]["status"], "success");
    assert!(o.stderr.contains("licences.apply exited 3"), "{}", o.stderr);
}

#[test]
fn a_line_outside_the_list_policy_refuses_the_run_before_any_command() {
    let env = setup("[list]\nallowed_options = [\"--rebuild\"]\neasyconfig_trees = []\n");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --rebuild\nBar-2.0-foss-2025a.eb --hooks=/tmp/h.py\n",
        &[],
    );
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(
        o.stderr.contains(
            "build list line `Bar-2.0-foss-2025a.eb --hooks=/tmp/h.py`: option `--hooks` is not in list.allowed_options"
        ),
        "{}",
        o.stderr
    );
    assert!(calls(&env, "eb.calls").is_empty(), "no line was built");
    let r = o.result.unwrap();
    assert_eq!(r["exit_code"], 78);

    let o = go(&env, "/tmp/Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 78, "{}", o.stderr);
    assert!(
        o.stderr
            .contains("easyconfig `/tmp/Foo-1.0-foss-2025a.eb` is neither a file name nor a path under list.easyconfig_trees"),
        "{}",
        o.stderr
    );
    assert!(calls(&env, "eb.calls").is_empty());

    let o = go(&env, "Foo-1.0-foss-2025a.eb --rebuild\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(calls(&env, "eb.calls").len(), 1);
}

#[test]
fn without_the_list_table_a_line_reaches_eb_as_written() {
    let env = setup("");
    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb --hooks=/tmp/h.py --robot /tmp\n",
        &[],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    let eb = calls(&env, "eb.calls");
    assert_eq!(eb.len(), 1);
    assert!(
        eb[0].starts_with("Foo-1.0-foss-2025a.eb --hooks=/tmp/h.py --robot /tmp"),
        "{}",
        eb[0]
    );
    assert_eq!(o.result.unwrap()["lines"][0]["status"], "success");
}

#[test]
fn a_required_module_that_an_exit_0_left_missing_fails_the_line() {
    let env = setup("[list]\nrequire_module = true\n");
    let o = go(&env, "Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 1, "{}", o.stderr);
    let r = o.result.unwrap();
    let lines = r["lines"].as_array().unwrap();
    assert_eq!(lines[0]["status"], "failed");
    assert_eq!(lines[0]["exit_code"], 0, "the command itself exited 0");
    let note = lines[0]["note"].as_str().unwrap();
    assert!(
        note.contains("left no module file")
            && note.contains("install/modules/all/Foo/1.0-foss-2025a[.lua]")
            && note.contains("list.require_module"),
        "{note}"
    );
    assert!(
        o.stderr.contains(
            "ERROR [build] cpu: Foo-1.0-foss-2025a: failed: exited 0 and left no module file"
        ),
        "{}",
        o.stderr
    );

    let o = go(
        &env,
        "Foo-1.0-foss-2025a.eb\n",
        &[("STUB_EB_INSTALLS", "Foo/1.0-foss-2025a.lua")],
    );
    assert_eq!(o.code, 0, "{}", o.stderr);
    assert_eq!(o.result.unwrap()["lines"][0]["status"], "success");
}

#[test]
fn a_build_type_refuses_a_line_that_names_its_own_destination() {
    let env = setup(
        "[build_types.production]\nrefuse_options = [\"--installp*\"]\nrefuse_easyconfigs = [\"Bar-*.eb\"]\n",
    );
    for list in [
        "Foo-1.0-foss-2025a.eb --installpath=/elsewhere\n",
        "Foo-1.0-foss-2025a.eb --installp /elsewhere\n",
        "Bar-2.0.eb\n",
    ] {
        let o = go(&env, list, &[]);
        assert_eq!(o.code, 78, "{list}: {}", o.stderr);
        assert!(
            o.stderr.contains("a production build refuses this line"),
            "{}",
            o.stderr
        );
        assert!(calls(&env, "eb.calls").is_empty(), "{list}");
    }
    let o = go(&env, "Foo-1.0-foss-2025a.eb\n", &[]);
    assert_eq!(o.code, 0, "{}", o.stderr);
}

#[test]
fn the_anchor_program_waits_until_it_is_signalled() {
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["anchor-hold", "/nonexistent/script"])
        .spawn()
        .unwrap();
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert!(
        child.try_wait().unwrap().is_none(),
        "anchor-hold ended by itself"
    );
    // SAFETY: the pid is that of the child this test started.
    unsafe {
        libc::kill(child.id() as i32, libc::SIGTERM);
    }
    let status = child.wait().unwrap();
    assert!(!status.success());
}

#[test]
fn an_anchor_without_its_slurm_programs_is_refused_by_check() {
    let env = setup(&format!("{ADMISSION}anchor = [\"-p\", \"short\"]\n"));
    let o = std::process::Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args(["check", "--site"])
        .arg(&env.site)
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&o.stderr);
    assert_eq!(o.status.code(), Some(2), "{err}");
    for key in ["scheduler.sbatch", "scheduler.squeue", "scheduler.scancel"] {
        assert!(err.contains(key), "{key}: {err}");
    }
}

#[test]
fn grouped_cpu_prerequisites_waves_share_one_slurm_allocation() {
    let env = setup("");
    let srun_stub = env.stubs.join("srun");
    write_exec(
        &srun_stub,
        r#"#!/bin/sh
D="${STUB_DIR:?}"
echo "$*" >> "$D/srun.calls"
# Skip srun options (--job-name=..., -p ..., etc.) until the wrapped command.
while [ $# -gt 0 ]; do
  case "$1" in
    --*=*) shift ;;
    -*) shift; [ $# -gt 0 ] && shift ;;
    *) break ;;
  esac
done
exec "$@"
"#,
    );
    let root = env.dir.path();
    let sp = root.join("shard-plan");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(
        sp.join("cpu-prerequisites.list"),
        "Alpha-1.0-foss-2025a.eb\nBeta-1.0-foss-2025a.eb\nGamma-1.0-foss-2025a.eb\nDelta-1.0-foss-2025a.eb\n",
    )
    .unwrap();
    std::fs::write(sp.join("shard-01.list"), "App-1.0-foss-2025a.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{
            "cpu_prerequisites": {
                "file": "cpu-prerequisites.list",
                "inode_footprint": 40,
                "waves": [
                    {"index": 0, "line_indices": [0, 1, 2], "modules": ["Alpha/1.0-foss-2025a", "Beta/1.0-foss-2025a", "Gamma/1.0-foss-2025a"]},
                    {"index": 1, "line_indices": [3], "modules": ["Delta/1.0-foss-2025a"]}
                ]
            },
            "prelude": {"file": null},
            "shards": [{"name": "shard-01", "file": "shard-01.list", "inode_footprint": 10}]
        }"#,
    )
    .unwrap();

    let base_toml = std::fs::read_to_string(&env.site).unwrap();
    let path_env = format!(
        "{}:{}",
        env.stubs.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    let write_slurm_site = |batching: &str, concurrency: u32| {
        let mut toml = base_toml.replace(
            "kind = \"local\"",
            &format!("kind = \"slurm\"\nlaunch = \"{}\"", srun_stub.display()),
        );
        toml.push_str(&format!(
            "\n[shards]\ncount = 2\neasyconfigs = [\"{}/ec\"]\nlift_cpu_prerequisites = true\nprelude_batching = \"{batching}\"\nprelude_concurrency = {concurrency}\n",
            root.display()
        ));
        std::fs::write(&env.site, toml).unwrap();
    };

    // 1) Default "waves" mode: 3 independent lines in Wave 0 share 1 srun allocation,
    //    Wave 1 (1 line) takes 1 srun allocation, shard-01 (1 line) takes 1 srun allocation.
    //    Total build srun allocations = 3 instead of 5!
    write_slurm_site("waves", 1);
    let list = root.join("list.txt");
    std::fs::write(&list, "App-1.0-foss-2025a.eb\n").unwrap();
    let res_path = root.join("result-waves.json");
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "run",
            "--site",
            env.site.to_str().unwrap(),
            "--list",
            list.to_str().unwrap(),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "rwaves",
            "--log-stamp",
            "20260101_000001",
            "--shard-plan",
            sp.to_str().unwrap(),
            "--result",
            res_path.to_str().unwrap(),
        ])
        .env("STUB_DIR", root)
        .env("PATH", &path_env)
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let srun_calls = calls(&env, "srun.calls");
    let build_sruns: Vec<&String> = srun_calls.iter().filter(|c| c.contains("-build")).collect();
    assert_eq!(
        build_sruns.len(),
        3,
        "expected 3 srun allocations (Wave 0 batch + Wave 1 + shard-01), got {}: {build_sruns:?}",
        build_sruns.len()
    );
    let res: Value = serde_json::from_slice(&std::fs::read(&res_path).unwrap()).unwrap();
    let lines = res["lines"].as_array().unwrap();
    assert_eq!(lines.len(), 5);
    for l in lines {
        assert_eq!(l["status"], "success", "{l}");
        let log_file = Path::new(l["log"].as_str().unwrap());
        assert!(
            log_file.is_file(),
            "missing per-line log {}",
            log_file.display()
        );
    }

    // 2) "unit" mode with prelude_concurrency = 2: ALL 4 cpu-prerequisites lines across
    //    BOTH waves share ONE single srun allocation, with Wave 0 finishing before Wave 1!
    let _ = std::fs::remove_file(root.join("srun.calls"));
    let _ = std::fs::remove_file(root.join("eb.calls"));
    write_slurm_site("unit", 2);
    let res_unit = root.join("result-unit.json");
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "run",
            "--site",
            env.site.to_str().unwrap(),
            "--list",
            list.to_str().unwrap(),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "runit",
            "--log-stamp",
            "20260101_000002",
            "--shard-plan",
            sp.to_str().unwrap(),
            "--result",
            res_unit.to_str().unwrap(),
        ])
        .env("STUB_DIR", root)
        .env("EASYBUILD_PARALLEL", "8")
        .env("PATH", &path_env)
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let srun_calls = calls(&env, "srun.calls");
    let build_sruns: Vec<&String> = srun_calls.iter().filter(|c| c.contains("-build")).collect();
    assert_eq!(
        build_sruns.len(),
        2,
        "expected 2 srun allocations (1 for entire cpu-prerequisites + 1 for shard-01), got {}: {build_sruns:?}",
        build_sruns.len()
    );
    let eb_order = calls(&env, "eb.calls");
    let delta_pos = eb_order
        .iter()
        .position(|c| c.starts_with("Delta-1.0"))
        .expect("Delta ran");
    for wave0 in ["Alpha-1.0", "Beta-1.0", "Gamma-1.0"] {
        let p = eb_order
            .iter()
            .position(|c| c.starts_with(wave0))
            .unwrap_or_else(|| panic!("{wave0} missing from {eb_order:?}"));
        assert!(
            p < delta_pos,
            "wave barrier violated: {wave0} at {p} vs Delta at {delta_pos}: {eb_order:?}"
        );
    }

    // 3) Failure inside a grouped wave records exact per-line failure without
    //    dropping independent peers, and still triggers keep_failed for the failed line.
    let _ = std::fs::remove_file(root.join("srun.calls"));
    let _ = std::fs::remove_file(root.join("eb.calls"));
    let _ = std::fs::remove_file(root.join("keeplogs.calls"));
    write_slurm_site("waves", 1);
    let res_fail = root.join("result-fail.json");
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "run",
            "--site",
            env.site.to_str().unwrap(),
            "--list",
            list.to_str().unwrap(),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "rfail",
            "--log-stamp",
            "20260101_000003",
            "--shard-plan",
            sp.to_str().unwrap(),
            "--result",
            res_fail.to_str().unwrap(),
        ])
        .env("STUB_DIR", root)
        .env("STUB_EB_FAIL", "Beta-1.0-foss-2025a")
        .env("PATH", &path_env)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    let rf: Value = serde_json::from_slice(&std::fs::read(&res_fail).unwrap()).unwrap();
    let by_ec = |ec: &str| {
        rf["lines"]
            .as_array()
            .unwrap()
            .iter()
            .find(|l| l["easyconfig"] == ec)
            .unwrap()
            .clone()
    };
    assert_eq!(by_ec("Alpha-1.0-foss-2025a.eb")["status"], "success");
    assert_eq!(by_ec("Beta-1.0-foss-2025a.eb")["status"], "failed");
    assert_eq!(by_ec("Beta-1.0-foss-2025a.eb")["exit_code"], 1);
    assert_eq!(by_ec("Gamma-1.0-foss-2025a.eb")["status"], "success");
    let kl = calls(&env, "keeplogs.calls");
    assert!(
        kl.iter()
            .any(|c| c.contains("failed 1 Beta-1.0-foss-2025a")),
        "keep_failed should run for the failed batched line: {kl:?}"
    );

    // 4) Legacy "line" mode keeps 1 srun allocation per line (5 total).
    let _ = std::fs::remove_file(root.join("srun.calls"));
    write_slurm_site("line", 1);
    let res_line = root.join("result-line.json");
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "run",
            "--site",
            env.site.to_str().unwrap(),
            "--list",
            list.to_str().unwrap(),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "rline",
            "--log-stamp",
            "20260101_000004",
            "--shard-plan",
            sp.to_str().unwrap(),
            "--result",
            res_line.to_str().unwrap(),
        ])
        .env("STUB_DIR", root)
        .env("PATH", &path_env)
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let srun_calls = calls(&env, "srun.calls");
    let build_sruns: Vec<&String> = srun_calls.iter().filter(|c| c.contains("-build")).collect();
    assert_eq!(build_sruns.len(), 5, "{build_sruns:?}");
}

/// `build_wrappers` applies to a line built inside a grouped allocation, as
/// to a line built alone: the wrapper runs the line's `eb` inside `run-batch`.
#[test]
fn a_build_wrapper_wraps_a_line_built_in_a_grouped_allocation() {
    let env = setup("");
    let root = env.dir.path();
    let wrap = env.stubs.join("wrap");
    write_exec(
        &wrap,
        "#!/bin/sh\necho \"$*\" >> \"${STUB_DIR:?}/wrap.calls\"\nshift\nexec \"$@\"\n",
    );
    let sp = root.join("shard-plan");
    std::fs::create_dir(&sp).unwrap();
    std::fs::write(
        sp.join("cpu-prerequisites.list"),
        "Alpha-1.0-foss-2025a.eb\nBeta-1.0-foss-2025a.eb\n",
    )
    .unwrap();
    std::fs::write(sp.join("shard-01.list"), "App-1.0-foss-2025a.eb\n").unwrap();
    std::fs::write(
        sp.join("plan.json"),
        r#"{
            "cpu_prerequisites": {
                "file": "cpu-prerequisites.list",
                "waves": [{"index": 0, "line_indices": [0, 1]}]
            },
            "prelude": {"file": null},
            "shards": [{"name": "shard-01", "file": "shard-01.list"}]
        }"#,
    )
    .unwrap();
    let mut toml = std::fs::read_to_string(&env.site).unwrap();
    toml.push_str(&format!(
        "\n[shards]\ncount = 2\neasyconfigs = [\"{}/ec\"]\nlift_cpu_prerequisites = true\n\n[build_wrappers]\n\"Beta-1.0-foss-2025a.eb\" = [\"{}\", \"--tag\"]\n",
        root.display(),
        wrap.display()
    ));
    std::fs::write(&env.site, toml).unwrap();
    let list = root.join("list.txt");
    std::fs::write(&list, "App-1.0-foss-2025a.eb\n").unwrap();
    let res_path = root.join("result.json");
    let out = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "run",
            "--site",
            env.site.to_str().unwrap(),
            "--list",
            list.to_str().unwrap(),
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--run-id",
            "rwrap",
            "--log-stamp",
            "20260101_000005",
            "--shard-plan",
            sp.to_str().unwrap(),
            "--result",
            res_path.to_str().unwrap(),
        ])
        .env("STUB_DIR", root)
        .env(
            "PATH",
            format!(
                "{}:{}",
                env.stubs.display(),
                std::env::var("PATH").unwrap_or_default()
            ),
        )
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let wrapped = calls(&env, "wrap.calls");
    assert_eq!(wrapped.len(), 1, "{wrapped:?}");
    assert!(
        wrapped[0].starts_with("--tag eb Beta-1.0-foss-2025a.eb"),
        "{wrapped:?}"
    );
    let res: Value = serde_json::from_slice(&std::fs::read(&res_path).unwrap()).unwrap();
    let log_dir = Path::new(res["log_dir"].as_str().unwrap());
    assert!(
        log_dir
            .join("build-batch-cpu-prerequisites-0.stdout.log")
            .is_file(),
        "the two lifted lines did not share one allocation"
    );
    let lines = res["lines"].as_array().unwrap();
    assert_eq!(lines.len(), 3, "{lines:?}");
    assert!(lines.iter().all(|l| l["status"] == "success"), "{lines:?}");
}
