//! `eb-pipeline closure`: publish and verify signed relocatable software
//! closures via `eb-local closure` and optional `eb-stack ledger` proofs.

use crate::exit::{self, Fail};
use crate::run::log;
use crate::schema::Site;
use crate::tools::Tool;
use serde::Serialize;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

const PHASE: &str = "closure";

/// Inputs for `eb-pipeline closure publish`.
pub struct PublishArgs<'a> {
    /// Validated site configuration.
    pub site: &'a Site,
    /// Optional target name from `[[targets]]`.
    pub target: Option<&'a str>,
    /// Root modules (`NAME/VERSION`) to package into the closure.
    pub modules: &'a [String],
    /// Destination archive path (`.tar.zst`, `.tar.gz`, or `.tar`).
    pub out: &'a Path,
    /// Optional user/project prefix override (`EB_LOCAL_PREFIX`).
    pub prefix: Option<&'a Path>,
    /// Optional CPU microarchitecture target passed as `eb-local closure export --target`.
    pub cpu_target: Option<&'a str>,
    /// Optional recipient inventory JSON passed as `--have`.
    pub have: Option<&'a Path>,
    /// Optional archive format override (`tar.zst`, `tar.gz`, `tar`, `zst`, `gz`).
    pub format: Option<&'a str>,
    /// Optional OpenSSH Ed25519 private key override passed as `--sign`.
    pub sign_key: Option<&'a Path>,
    /// Optional signed restricted-export grant passed as `--grant`.
    pub grant: Option<&'a Path>,
    /// Include cached EasyBuild sources in the archive.
    pub include_sources: bool,
    /// Include secret-scrubbed EasyBuild build logs in the archive.
    pub include_logs: bool,
}

/// Structured result returned by `eb-pipeline closure publish`.
#[derive(Debug, Clone, Serialize)]
pub struct PublishReport {
    /// Report schema version, always `1`.
    pub schema_version: u32,
    /// Report kind, always `"pipeline-closure-publish"`.
    pub kind: &'static str,
    /// Path to the exported closure archive.
    pub archive: String,
    /// Canonical closure digest from `eb-local closure export`.
    pub closure_id: String,
    /// SHA-256 of the archive bytes on disk.
    pub archive_sha256: String,
    /// Archive format (`zst`, `gz`, or `tar`).
    pub format: String,
    /// Modules bundled in the archive.
    pub modules: Vec<String>,
    /// Detached OpenSSH SSHSIG path when signing was configured.
    pub sig_path: Option<String>,
    /// Appended `eb-stack` ledger record index when ledger publishing is configured.
    pub ledger_index: Option<u64>,
    /// Detached `eb-stack` RFC 9162 inclusion proof path when ledger publishing is configured.
    pub ledger_proof_path: Option<String>,
}

/// Inputs for `eb-pipeline closure verify`.
pub struct VerifyArgs<'a> {
    /// Validated site configuration.
    pub site: &'a Site,
    /// Closure archive path to verify.
    pub archive: &'a Path,
    /// Optional explicit detached `.sig` path.
    pub sig: Option<&'a Path>,
    /// Optional explicit OpenSSH `allowed_signers` file.
    pub allowed_signers: Option<&'a Path>,
    /// Optional explicit detached `.ledger-proof.json` path.
    pub ledger_proof: Option<&'a Path>,
    /// Optional explicit `eb-stack` ledger Ed25519 public key.
    pub ledger_pubkey: Option<&'a Path>,
    /// Request JSON output from `eb-local closure verify --json`.
    pub json: bool,
}

/// Normalize a closure format string to the short token `eb-local closure export --format` expects.
pub fn normalize_format(raw: &str) -> Result<&'static str, Fail> {
    match raw {
        "tar.zst" | "zst" => Ok("zst"),
        "tar.gz" | "gz" => Ok("gz"),
        "tar" => Ok("tar"),
        other => Err(Fail::usage(format!(
            "closure format `{other}` must be one of tar.zst, tar.gz, tar, zst, gz"
        ))),
    }
}

/// Export a closure archive via `eb-local`, optionally sign it, append an
/// `action = "closure"` record to the configured `eb-stack` ledger, and write
/// a detached RFC 9162 inclusion proof packet beside the archive.
pub fn publish(args: &PublishArgs<'_>) -> Result<PublishReport, Fail> {
    let conf = args.site.closure_on().ok_or_else(|| {
        Fail::new(
            exit::REFUSED,
            "closure publish requires [closure] enabled = true in the site file",
        )
    })?;
    if args.modules.is_empty() {
        return Err(Fail::usage("closure publish requires at least one module"));
    }
    let selected_target = match args.target {
        Some(t) => Some(args.site.target(t)?),
        None => None,
    };

    let fmt = normalize_format(args.format.unwrap_or(&conf.format))?;
    let sign_key: Option<PathBuf> = args
        .sign_key
        .map(Path::to_path_buf)
        .or_else(|| conf.sign_key.as_ref().map(PathBuf::from));
    let effective_cpu_target = args
        .cpu_target
        .or_else(|| selected_target.and_then(|t| t.cpu_target.as_deref()));

    let eb_local = Tool::EbLocal.bin(args.site);
    let mut cmd = Command::new(&eb_local);
    cmd.args(["closure", "export"])
        .args(args.modules)
        .arg("-o")
        .arg(args.out)
        .args(["--format", fmt, "--json"])
        .stdin(Stdio::null());
    if let Some(cpu) = effective_cpu_target {
        cmd.args(["--target", cpu]);
    }
    if let Some(have) = args.have {
        cmd.arg("--have").arg(have);
    }
    if let Some(grant) = args.grant {
        cmd.arg("--grant").arg(grant);
    }
    if args.include_sources {
        cmd.arg("--include-sources");
    }
    if args.include_logs {
        cmd.arg("--include-logs");
    }
    if let Some(key) = &sign_key {
        cmd.arg("--sign").arg(key);
    }
    if let Some(prefix) = args.prefix {
        cmd.env("EB_LOCAL_PREFIX", prefix);
    }

    let out = cmd.output().map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot start `{eb_local} closure export`: {e}"),
        )
    })?;
    if !out.status.success() {
        let code = map_tool_exit(out.status.code());
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(Fail::new(
            code,
            format!("`{eb_local} closure export` failed: {}", stderr.trim()),
        ));
    }

    let export_doc: Value = serde_json::from_slice(&out.stdout).map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot parse `{eb_local} closure export --json` output: {e}"),
        )
    })?;
    let closure_id = export_doc
        .get("closure_id")
        .and_then(Value::as_str)
        .ok_or_else(|| Fail::new(exit::FAILED, "export receipt missing closure_id"))?
        .to_string();
    let archive_sha256 = export_doc
        .get("archive_sha256")
        .and_then(Value::as_str)
        .ok_or_else(|| Fail::new(exit::FAILED, "export receipt missing archive_sha256"))?
        .to_string();
    let source_prefix = export_doc
        .get("source_prefix")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    let recorded_target = export_doc
        .get("target")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| effective_cpu_target.map(str::to_string))
        .or_else(|| args.target.map(str::to_string))
        .or_else(|| {
            args.site
                .targets
                .first()
                .and_then(|t| t.cpu_target.clone().or_else(|| Some(t.name.clone())))
        })
        .unwrap_or_else(|| "unknown".to_string());
    let bundled_modules: Vec<String> = export_doc
        .get("modules")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_else(|| args.modules.to_vec());
    let sig_path = if sign_key.is_some() {
        let candidate = PathBuf::from(format!("{}.sig", args.out.display()));
        if !candidate.is_file() {
            return Err(Fail::new(
                exit::FAILED,
                format!(
                    "`{eb_local} closure export` succeeded with --sign but did not write {}",
                    candidate.display()
                ),
            ));
        }
        Some(candidate.display().to_string())
    } else {
        None
    };

    let mut ledger_index = None;
    let mut ledger_proof_path = None;

    if let (Some(ledger_log), Some(ledger_key), Some(ledger_head)) = (
        conf.ledger_log.as_deref(),
        conf.ledger_key.as_deref(),
        conf.ledger_head.as_deref(),
    ) {
        let eb_stack = Tool::EbStack.bin(args.site);
        let stack_label = conf
            .stack
            .as_deref()
            .or(args.site.site.stack_generation.as_deref())
            .unwrap_or(&args.site.site.name);
        let actor = conf.actor.as_deref().unwrap_or(&args.site.site.name);
        let location = if source_prefix.is_empty() {
            args.site.filesystems.install_root.clone()
        } else {
            source_prefix.clone()
        };
        let record_val = json!({
            "actor": actor,
            "stack": stack_label,
            "target": recorded_target,
            "module": args.modules[0],
            "location": location,
            "action": "closure",
            "build": {
                "event_id": format!("closure:{closure_id}:{archive_sha256}"),
            },
            "closure": {
                "closure_id": closure_id,
                "archive_sha256": archive_sha256,
                "format": format_label(fmt),
                "modules": bundled_modules,
                "archive": args.out.file_name().and_then(|n| n.to_str()).unwrap_or_default(),
            }
        });

        let rec_path = write_temp_record(&record_val)?;
        let append_res = Command::new(&eb_stack)
            .args(["ledger", "append"])
            .arg(&rec_path)
            .args([
                "--log",
                ledger_log,
                "--key",
                ledger_key,
                "--head-out",
                ledger_head,
            ])
            .stdin(Stdio::null())
            .output();
        let _ = std::fs::remove_file(&rec_path);
        let append_out = append_res.map_err(|e| {
            Fail::new(
                exit::FAILED,
                format!("cannot start `{eb_stack} ledger append`: {e}"),
            )
        })?;
        if !append_out.status.success() {
            let stderr = String::from_utf8_lossy(&append_out.stderr);
            return Err(Fail::new(
                exit::FAILED,
                format!("`{eb_stack} ledger append` failed: {}", stderr.trim()),
            ));
        }
        let append_stdout = String::from_utf8_lossy(&append_out.stdout);
        let idx = parse_ledger_record_index(&append_stdout).ok_or_else(|| {
            Fail::new(
                exit::FAILED,
                format!(
                    "cannot read record index from `{eb_stack} ledger append` output: {}",
                    append_stdout.trim()
                ),
            )
        })?;

        let proof_file = PathBuf::from(format!("{}.ledger-proof.json", args.out.display()));
        let mut prove_cmd = Command::new(&eb_stack);
        prove_cmd
            .args([
                "ledger",
                "prove",
                "--log",
                ledger_log,
                "--record",
                &idx.to_string(),
                "--head",
                ledger_head,
            ])
            .arg("--out")
            .arg(&proof_file)
            .stdin(Stdio::null());
        if let Some(pk) = conf.ledger_pubkey.as_deref() {
            prove_cmd.args(["--public-key", pk]);
        }
        let prove_out = prove_cmd.output().map_err(|e| {
            Fail::new(
                exit::FAILED,
                format!("cannot start `{eb_stack} ledger prove`: {e}"),
            )
        })?;
        if !prove_out.status.success() {
            let stderr = String::from_utf8_lossy(&prove_out.stderr);
            return Err(Fail::new(
                exit::FAILED,
                format!("`{eb_stack} ledger prove` failed: {}", stderr.trim()),
            ));
        }
        log(
            "INFO",
            PHASE,
            &args.site.site.name,
            &format!(
                "recorded closure {} at ledger index {} and wrote {}",
                closure_id,
                idx,
                proof_file.display()
            ),
        );
        ledger_index = Some(idx);
        ledger_proof_path = Some(proof_file.display().to_string());
    }

    Ok(PublishReport {
        schema_version: 1,
        kind: "pipeline-closure-publish",
        archive: args.out.display().to_string(),
        closure_id,
        archive_sha256,
        format: format_label(fmt).to_string(),
        modules: bundled_modules,
        sig_path,
        ledger_index,
        ledger_proof_path,
    })
}

/// Verify a closure archive (and any configured or accompanying detached
/// OpenSSH SSHSIG signature and `eb-stack` RFC 9162 ledger proof) via
/// `eb-local closure verify`.
pub fn verify(args: &VerifyArgs<'_>) -> Result<String, Fail> {
    let conf = args.site.closure.as_ref();
    let eb_local = Tool::EbLocal.bin(args.site);

    let default_sig = PathBuf::from(format!("{}.sig", args.archive.display()));
    let sig: Option<PathBuf> = args
        .sig
        .map(Path::to_path_buf)
        .or_else(|| default_sig.is_file().then_some(default_sig));
    let allowed_signers: Option<PathBuf> =
        args.allowed_signers.map(Path::to_path_buf).or_else(|| {
            conf.and_then(|c| c.allowed_signers.as_ref())
                .map(PathBuf::from)
        });

    let default_proof = PathBuf::from(format!("{}.ledger-proof.json", args.archive.display()));
    let ledger_proof: Option<PathBuf> = args
        .ledger_proof
        .map(Path::to_path_buf)
        .or_else(|| default_proof.is_file().then_some(default_proof));
    let ledger_pubkey: Option<PathBuf> = args.ledger_pubkey.map(Path::to_path_buf).or_else(|| {
        conf.and_then(|c| c.ledger_pubkey.as_ref())
            .map(PathBuf::from)
    });

    // Fail closed when a trust root is configured or requested but its
    // detached artifact is absent — never silently skip verification.
    if allowed_signers.is_some() && sig.is_none() {
        return Err(Fail::new(
            exit::REFUSED,
            format!(
                "closure signature {}.sig is missing while allowed_signers is configured",
                args.archive.display()
            ),
        ));
    }
    if ledger_pubkey.is_some() && ledger_proof.is_none() {
        return Err(Fail::new(
            exit::REFUSED,
            format!(
                "closure ledger proof {}.ledger-proof.json is missing while ledger_pubkey is configured",
                args.archive.display()
            ),
        ));
    }

    let mut cmd = Command::new(&eb_local);
    cmd.args(["closure", "verify"])
        .arg(args.archive)
        .stdin(Stdio::null());
    if let Some(p) = &sig {
        if allowed_signers.is_some() || args.sig.is_some() {
            cmd.arg("--sig").arg(p);
        }
    }
    if let Some(p) = &allowed_signers {
        cmd.arg("--allowed-signers").arg(p);
    }
    if let Some(p) = &ledger_proof {
        if ledger_pubkey.is_some() || args.ledger_proof.is_some() {
            cmd.arg("--ledger-proof").arg(p);
        }
    }
    if let Some(p) = &ledger_pubkey {
        cmd.arg("--ledger-pubkey").arg(p);
    }
    if args.json {
        cmd.arg("--json");
    }

    let out = cmd.output().map_err(|e| {
        Fail::new(
            exit::FAILED,
            format!("cannot start `{eb_local} closure verify`: {e}"),
        )
    })?;
    if !out.status.success() {
        let code = map_tool_exit(out.status.code());
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let detail = if !stderr.trim().is_empty() {
            stderr.trim()
        } else {
            stdout.trim()
        };
        return Err(Fail::new(
            code,
            format!("`{eb_local} closure verify` failed: {detail}"),
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn format_label(short: &str) -> &'static str {
    match short {
        "zst" => "tar.zst",
        "gz" => "tar.gz",
        _ => "tar",
    }
}

fn map_tool_exit(code: Option<i32>) -> i32 {
    match code {
        Some(2) => exit::USAGE,
        _ => exit::FAILED,
    }
}

fn parse_ledger_record_index(stdout: &str) -> Option<u64> {
    for line in stdout.lines() {
        let rest = line
            .strip_prefix("appended record ")
            .or_else(|| line.strip_prefix("already recorded record "));
        if let Some(rest) = rest {
            if let Some(tok) = rest.split_whitespace().next() {
                if let Ok(n) = tok.parse::<u64>() {
                    return Some(n);
                }
            }
        }
    }
    None
}

fn write_temp_record(record: &Value) -> Result<PathBuf, Fail> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let bytes = serde_json::to_vec(record)
        .map_err(|e| Fail::new(exit::FAILED, format!("cannot encode ledger record: {e}")))?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    for _ in 0..32 {
        let path = std::env::temp_dir().join(format!(
            "eb-pipeline-closure-record-{}-{now}-{}.json",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
        {
            Ok(mut file) => {
                file.write_all(&bytes).map_err(|e| {
                    let _ = std::fs::remove_file(&path);
                    Fail::new(
                        exit::FAILED,
                        format!(
                            "cannot write temporary ledger record {}: {e}",
                            path.display()
                        ),
                    )
                })?;
                return Ok(path);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => {
                return Err(Fail::new(
                    exit::FAILED,
                    format!(
                        "cannot create temporary ledger record {}: {e}",
                        path.display()
                    ),
                ));
            }
        }
    }
    Err(Fail::new(
        exit::FAILED,
        "cannot allocate unique temporary ledger record path",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_appended_and_replayed_record_indices() {
        assert_eq!(
            parse_ledger_record_index("appended record 42 id abc; head size 43 root def\n"),
            Some(42)
        );
        assert_eq!(
            parse_ledger_record_index("already recorded record 7 id abc; head size 8 root def\n"),
            Some(7)
        );
        assert_eq!(parse_ledger_record_index("unrelated output\n"), None);
    }

    #[test]
    fn normalizes_closure_formats() {
        assert_eq!(normalize_format("tar.zst").unwrap(), "zst");
        assert_eq!(normalize_format("zst").unwrap(), "zst");
        assert_eq!(normalize_format("tar.gz").unwrap(), "gz");
        assert_eq!(normalize_format("gz").unwrap(), "gz");
        assert_eq!(normalize_format("tar").unwrap(), "tar");
        assert!(normalize_format("zip").is_err());
    }
}
