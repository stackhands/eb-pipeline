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
    /// Exact command argv: `eb ...`, a `build_wrappers` wrapper around it, or
    /// the `exec rebuild` dispatch of a staged rebuild.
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
        if interrupted_sig().is_some() || fatal.lock().unwrap_or_else(|e| e.into_inner()).is_some()
        {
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

    fn item(dir: &Path, stem: &str, argv: &[&str]) -> BatchItem {
        BatchItem {
            stem: stem.into(),
            argv: argv.iter().map(|a| (*a).to_string()).collect(),
            env: BTreeMap::new(),
            log_path: dir.join(format!("{stem}.stdout.log")),
        }
    }

    fn run(dir: &Path, spec: &BatchSpec) -> (i32, BatchReport) {
        let spec_path = dir.join("spec.json");
        let report_path = dir.join("report.json");
        std::fs::write(&spec_path, serde_json::to_vec(spec).unwrap()).unwrap();
        let code = execute(&spec_path, &report_path).unwrap();
        let report = serde_json::from_slice(&std::fs::read(&report_path).unwrap()).unwrap();
        (code, report)
    }

    #[test]
    fn a_later_wave_starts_only_after_the_earlier_wave_finished() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let spec = BatchSpec {
            concurrency: 2,
            waves: vec![
                vec![
                    item(d, "A", &["sleep", "0.2"]),
                    item(d, "B", &["sleep", "0.2"]),
                ],
                vec![item(d, "C", &["true"])],
            ],
        };
        let (code, report) = run(d, &spec);
        assert_eq!(code, 0);
        let stems: Vec<&str> = report.items.iter().map(|r| r.stem.as_str()).collect();
        assert_eq!(stems.len(), 3, "{stems:?}");
        assert_eq!(stems[2], "C", "{stems:?}");
        assert!(report.items.iter().all(|r| r.exit_code == 0));
        for r in &report.items[..2] {
            assert!(r.duration_ms >= 150, "{r:?}");
        }
        for s in ["A", "B", "C"] {
            assert!(d.join(format!("{s}.stdout.log")).is_file(), "{s}");
        }
    }

    #[test]
    fn failing_item_does_not_drop_peers_in_same_wave() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let spec = BatchSpec {
            concurrency: 1,
            waves: vec![vec![
                item(d, "ok1", &["true"]),
                item(d, "bad", &["false"]),
                item(d, "ok2", &["true"]),
            ]],
        };
        let (code, report) = run(d, &spec);
        assert_eq!(code, 1);
        let codes: Vec<(&str, i32)> = report
            .items
            .iter()
            .map(|r| (r.stem.as_str(), r.exit_code))
            .collect();
        assert_eq!(codes, vec![("ok1", 0), ("bad", 1), ("ok2", 0)]);
    }

    #[test]
    fn a_program_that_does_not_exist_is_exit_127() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let spec = BatchSpec {
            concurrency: 1,
            waves: vec![vec![item(d, "gone", &["/nonexistent/eb-pipeline-test"])]],
        };
        let (code, report) = run(d, &spec);
        assert_eq!(code, 127);
        assert_eq!(report.items[0].exit_code, 127);
    }

    #[test]
    fn one_build_at_a_time_keeps_the_parallelism_it_was_given() {
        assert_eq!(scaled_parallel(1), None);
        assert_eq!(scaled_parallel(0), None);
    }
}
