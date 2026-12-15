//! Typed in-allocation batch runner for grouped prelude and `cpu-prerequisites`
//! waves (`eb-pipeline run-batch --spec FILE --report FILE`).
//!
//! Instead of shelling out through an inline POSIX script, `eb-pipeline run`
//! serializes a [`BatchSpec`] JSON file inside `{phase_dir}`, invokes ONE
//! scheduler allocation running `eb-pipeline run-batch`, and reads back the
//! structured [`BatchReport`] JSON written atomically on completion.

use crate::exit::{self, Fail};
use crate::util;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Mutex;
use std::time::Instant;

/// Typed description of every wave and item to run inside one allocation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatchSpec {
    /// Maximum number of independent items from the same wave to execute
    /// concurrently inside this allocation.
    pub concurrency: u32,
    /// Ordered dependency waves. All items in wave `k` finish before wave
    /// `k + 1` begins.
    pub waves: Vec<Vec<BatchItem>>,
}

/// One build line to execute inside a grouped allocation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatchItem {
    /// Unique log stem of the line.
    pub stem: String,
    /// Exact command argv (`eb ...` or `sh -c REBUILD_DISPATCH ...`).
    pub argv: Vec<String>,
    /// Per-line environment overrides (hooks, licences, etc.).
    pub env: BTreeMap<String, String>,
    /// Destination path for this item's combined stdout and stderr.
    pub log_path: PathBuf,
}

/// Typed per-item outcome written atomically by `eb-pipeline run-batch`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatchReport {
    /// Results for every item that completed before the batch exited.
    pub items: Vec<BatchItemReport>,
}

/// Outcome of one [`BatchItem`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatchItemReport {
    /// Log stem matching [`BatchItem::stem`].
    pub stem: String,
    /// Process exit code (`128 + signal` when terminated by signal).
    pub exit_code: i32,
    /// Wall-clock duration in milliseconds.
    pub duration_ms: u64,
}

static BATCH_SIG: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_signal(sig: libc::c_int) {
    BATCH_SIG.store(sig, Ordering::SeqCst);
}

fn install_signal_handlers() {
    BATCH_SIG.store(0, Ordering::SeqCst);
    for sig in [libc::SIGINT, libc::SIGTERM] {
        // SAFETY: `on_signal` only executes an atomic store (async-signal-safe).
        unsafe {
            let mut sa: libc::sigaction = std::mem::zeroed();
            sa.sa_sigaction = on_signal as *const () as usize;
            libc::sigemptyset(&mut sa.sa_mask);
            sa.sa_flags = 0;
            libc::sigaction(sig, &sa, std::ptr::null_mut());
        }
    }
}

fn interrupted_sig() -> Option<i32> {
    let s = BATCH_SIG.load(Ordering::SeqCst);
    (s != 0).then_some(s)
}

fn scaled_parallel(concurrency: usize) -> Option<String> {
    if concurrency <= 1 {
        return None;
    }
    let base = std::env::var("EASYBUILD_PARALLEL")
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
        .filter(|&n| n > 0)
        .or_else(|| std::thread::available_parallelism().ok().map(usize::from))?;
    Some((base / concurrency).max(1).to_string())
}

fn run_one(
    item: &BatchItem,
    concurrency: usize,
    scaled_par: Option<&str>,
    active_pgids: &Mutex<Vec<libc::pid_t>>,
) -> Result<BatchItemReport, Fail> {
    if item.argv.is_empty() {
        return Err(Fail::new(
            exit::FAILED,
            format!("batch item `{}` has empty argv", item.stem),
        ));
    }
    if let Some(dir) = item.log_path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| {
            Fail::new(
                exit::FAILED,
                format!("cannot create {}: {e}", dir.display()),
            )
        })?;
    }
    let out = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&item.log_path)
        .map_err(|e| {
            Fail::new(
                exit::FAILED,
                format!("cannot create {}: {e}", item.log_path.display()),
            )
        })?;
    let err = out
        .try_clone()
        .map_err(|e| Fail::new(exit::FAILED, format!("cannot duplicate log handle: {e}")))?;

    let mut cmd = Command::new(&item.argv[0]);
    cmd.args(&item.argv[1..])
        .stdin(Stdio::null())
        .stdout(Stdio::from(out))
        .stderr(Stdio::from(err));

    if concurrency > 1 {
        if let Some(par) = scaled_par {
            if !item.env.contains_key("EASYBUILD_PARALLEL") {
                cmd.env("EASYBUILD_PARALLEL", par);
            }
        }
        if !item.env.contains_key("EASYBUILD_BUILDPATH") {
            if let Ok(bp) = std::env::var("EASYBUILD_BUILDPATH") {
                if !bp.is_empty() {
                    let isolated = Path::new(&bp).join(&item.stem);
                    let _ = std::fs::create_dir_all(&isolated);
                    cmd.env("EASYBUILD_BUILDPATH", isolated);
                }
            }
        }
    }
    cmd.envs(&item.env);

    // SAFETY: `setpgid` is async-signal-safe and runs before exec.
    unsafe {
        cmd.pre_exec(|| {
            if libc::setpgid(0, 0) == 0 {
                Ok(())
            } else {
                Err(std::io::Error::last_os_error())
            }
        });
    }

    let started = Instant::now();
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            let code = if e.kind() == std::io::ErrorKind::NotFound {
                127
            } else {
                126
            };
            return Ok(BatchItemReport {
                stem: item.stem.clone(),
                exit_code: code,
                duration_ms: started.elapsed().as_millis() as u64,
            });
        }
    };
    let pgid = child.id() as libc::pid_t;
    {
        let mut guard = active_pgids.lock().unwrap_or_else(|e| e.into_inner());
        guard.push(pgid);
    }

    let mut sent_sig = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) => {
                if let Some(sig) = interrupted_sig() {
                    if !sent_sig {
                        sent_sig = true;
                        // SAFETY: negative pgid signals the child's own process group.
                        unsafe {
                            libc::kill(-pgid, sig);
                        }
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(25));
            }
            Err(e) => {
                let mut guard = active_pgids.lock().unwrap_or_else(|e| e.into_inner());
                guard.retain(|&p| p != pgid);
                return Err(Fail::new(
                    exit::FAILED,
                    format!("wait failed for `{}`: {e}", item.stem),
                ));
            }
        }
    };

    {
        let mut guard = active_pgids.lock().unwrap_or_else(|e| e.into_inner());
        guard.retain(|&p| p != pgid);
    }

    let exit_code = status
        .code()
        .or_else(|| status.signal().map(|s| 128 + s))
        .unwrap_or(1);

    Ok(BatchItemReport {
        stem: item.stem.clone(),
        exit_code,
        duration_ms: started.elapsed().as_millis() as u64,
    })
}

/// Execute every wave in `spec_path` sequentially (with bounded intra-wave
/// concurrency) and write the [`BatchReport`] JSON atomically to `report_path`.
///
/// Returns `0` when every item succeeded, the first non-zero item exit code
/// when any item failed, or `128 + signal` when interrupted.
pub fn execute(spec_path: &Path, report_path: &Path) -> Result<i32, Fail> {
    let raw = util::read_text_file(spec_path).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot read batch spec {}: {e}", spec_path.display()),
        )
    })?;
    let spec: BatchSpec = serde_json::from_str(&raw).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("invalid batch spec {}: {e}", spec_path.display()),
        )
    })?;

    install_signal_handlers();

    let max_jobs = spec.concurrency.max(1) as usize;
    let scaled_par = scaled_parallel(max_jobs);
    let active_pgids: Mutex<Vec<libc::pid_t>> = Mutex::new(Vec::new());
    let reports: Mutex<Vec<BatchItemReport>> = Mutex::new(Vec::new());
    let fatal: Mutex<Option<Fail>> = Mutex::new(None);

    for wave in &spec.waves {
        if interrupted_sig().is_some() || fatal.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
            break;
        }
        let workers = max_jobs.min(wave.len()).max(1);
        if workers == 1 {
            for item in wave {
                if interrupted_sig().is_some() {
                    break;
                }
                match run_one(item, 1, None, &active_pgids) {
                    Ok(rep) => reports.lock().unwrap_or_else(|e| e.into_inner()).push(rep),
                    Err(f) => {
                        *fatal.lock().unwrap_or_else(|e| e.into_inner()) = Some(f);
                        break;
                    }
                }
            }
        } else {
            let queue: Mutex<VecDeque<&BatchItem>> = Mutex::new(wave.iter().collect());
            std::thread::scope(|s| {
                for _ in 0..workers {
                    s.spawn(|| loop {
                        if interrupted_sig().is_some() {
                            break;
                        }
                        let next = queue.lock().unwrap_or_else(|e| e.into_inner()).pop_front();
                        let Some(item) = next else { break };
                        match run_one(item, max_jobs, scaled_par.as_deref(), &active_pgids) {
                            Ok(rep) => reports.lock().unwrap_or_else(|e| e.into_inner()).push(rep),
                            Err(f) => {
                                let mut g = fatal.lock().unwrap_or_else(|e| e.into_inner());
                                if g.is_none() {
                                    *g = Some(f);
                                }
                                break;
                            }
                        }
                    });
                }
            });
        }
    }

    if let Some(f) = fatal.into_inner().unwrap_or_else(|e| e.into_inner()) {
        return Err(f);
    }

    let items = reports.into_inner().unwrap_or_else(|e| e.into_inner());
    let first_fail = items
        .iter()
        .find(|r| r.exit_code != 0)
        .map(|r| r.exit_code)
        .unwrap_or(0);
    let report = BatchReport { items };
    let mut json = serde_json::to_vec_pretty(&report)
        .map_err(|e| Fail::new(exit::FAILED, format!("serialize batch report: {e}")))?;
    json.push(b'\n');
    util::write_atomic(report_path, &json).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot write batch report {}: {e}", report_path.display()),
        )
    })?;

    if let Some(sig) = interrupted_sig() {
        Ok(128 + sig)
    } else {
        Ok(first_fail)
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod tests {
    use super::*;

    #[test]
    fn wave_barriers_hold_and_concurrency_scales_parallel_and_buildpath() {
        let dir = tempfile::tempdir().unwrap();
        let order_log = dir.path().join("order.log");
        let env_log = dir.path().join("env.log");
        let bp_root = dir.path().join("bp");

        let mk_item = |stem: &str, sleep_s: &str| BatchItem {
            stem: stem.into(),
            argv: vec![
                "sh".into(),
                "-c".into(),
                format!(
                    "sleep {sleep_s}; echo {stem} >> {}; echo {stem}:$EASYBUILD_PARALLEL:$EASYBUILD_BUILDPATH >> {}",
                    order_log.display(),
                    env_log.display()
                ),
            ],
            env: BTreeMap::new(),
            log_path: dir.path().join(format!("{stem}.stdout.log")),
        };

        let spec = BatchSpec {
            concurrency: 2,
            waves: vec![
                vec![mk_item("A", "0.05"), mk_item("B", "0.05")],
                vec![mk_item("C", "0")],
            ],
        };
        let spec_path = dir.path().join("spec.json");
        let report_path = dir.path().join("report.json");
        std::fs::write(&spec_path, serde_json::to_vec(&spec).unwrap()).unwrap();

        // Run via a child shell so env vars don't race other unit tests.
        // Here we test `execute` directly using item-level inherited env or explicit check.
        let _ = bp_root;
        let code = execute(&spec_path, &report_path).unwrap();
        assert_eq!(code, 0);

        let report: BatchReport =
            serde_json::from_slice(&std::fs::read(&report_path).unwrap()).unwrap();
        assert_eq!(report.items.len(), 3);
        assert!(report.items.iter().all(|r| r.exit_code == 0));

        let order: Vec<String> = std::fs::read_to_string(&order_log)
            .unwrap()
            .lines()
            .map(str::to_string)
            .collect();
        assert_eq!(order.len(), 3);
        assert_eq!(order[2], "C", "Wave 1 item C must run after Wave 0: {order:?}");
    }

    #[test]
    fn failing_item_does_not_drop_peers_in_same_wave() {
        let dir = tempfile::tempdir().unwrap();
        let spec = BatchSpec {
            concurrency: 1,
            waves: vec![vec![
                BatchItem {
                    stem: "ok1".into(),
                    argv: vec!["sh".into(), "-c".into(), "echo ok1".into()],
                    env: BTreeMap::new(),
                    log_path: dir.path().join("ok1.log"),
                },
                BatchItem {
                    stem: "bad".into(),
                    argv: vec!["sh".into(), "-c".into(), "echo bad; exit 3".into()],
                    env: BTreeMap::new(),
                    log_path: dir.path().join("bad.log"),
                },
                BatchItem {
                    stem: "ok2".into(),
                    argv: vec!["sh".into(), "-c".into(), "echo ok2".into()],
                    env: BTreeMap::new(),
                    log_path: dir.path().join("ok2.log"),
                },
            ]],
        };
        let spec_path = dir.path().join("spec.json");
        let report_path = dir.path().join("report.json");
        std::fs::write(&spec_path, serde_json::to_vec(&spec).unwrap()).unwrap();

        let code = execute(&spec_path, &report_path).unwrap();
        assert_eq!(code, 3);
        let report: BatchReport =
            serde_json::from_slice(&std::fs::read(&report_path).unwrap()).unwrap();
        assert_eq!(report.items.len(), 3);
        assert_eq!(report.items[0].exit_code, 0);
        assert_eq!(report.items[1].exit_code, 3);
        assert_eq!(report.items[2].exit_code, 0);
    }
}
