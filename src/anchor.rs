//! The admission anchor: a Slurm job held for the whole of a run, whose id
//! the run's inode reservations carry, so that `stack admit` counts them
//! while the run lives and not after.

use crate::exit::{self, Fail};
use std::io::Write;
use std::process::{Command, Stdio};
use std::time::Duration;

/// The batch script of the anchor job: the kernel runs `tail -f SCRIPT`,
/// which waits until the job is cancelled; no shell starts.
pub const SCRIPT: &str = "#!/usr/bin/tail -f\n";

/// A held anchor job; dropping it cancels the job.
pub struct Anchor {
    id: String,
}

impl Anchor {
    /// The Slurm job id.
    pub fn id(&self) -> &str {
        &self.id
    }
}

impl Drop for Anchor {
    fn drop(&mut self) {
        let _ = Command::new("scancel")
            .arg(&self.id)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

/// The job id of `sbatch --parsable` output: `ID` or `ID;CLUSTER`.
pub fn parsable_id(out: &str) -> Option<String> {
    let id = out.trim().split(';').next()?.trim();
    (!id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()) && !id.starts_with('0'))
        .then(|| id.to_string())
}

/// Submit the anchor job with the `sbatch` arguments `args` and the job
/// name `name`, and wait until it runs, at most `wait` seconds, looking
/// every `poll` seconds; 78 when it cannot be submitted, ends before it
/// runs or does not start in time. `stop` is asked between looks and ends
/// the wait with its code.
pub fn hold(
    args: &[String],
    name: &str,
    wait: u64,
    poll: u64,
    stop: &dyn Fn() -> Option<i32>,
) -> Result<Anchor, Fail> {
    let refused = |m: String| Fail::new(exit::REFUSED, format!("admission anchor: {m}"));
    let mut child = Command::new("sbatch")
        .arg("--parsable")
        .args(args)
        .arg(format!("--job-name={name}"))
        .arg("--output=/dev/null")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| refused(format!("cannot run sbatch: {e}")))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(SCRIPT.as_bytes())
            .map_err(|e| refused(format!("cannot give sbatch its script: {e}")))?;
    }
    let out = child
        .wait_with_output()
        .map_err(|e| refused(format!("sbatch: {e}")))?;
    if !out.status.success() {
        return Err(refused("sbatch did not submit the job".into()));
    }
    let id = parsable_id(&String::from_utf8_lossy(&out.stdout))
        .ok_or_else(|| refused("sbatch printed no job id".into()))?;
    // From here the job exists: dropping the anchor cancels it.
    let anchor = Anchor { id };
    let mut waited = 0;
    loop {
        let state = Command::new("squeue")
            .args(["-h", "-j", anchor.id(), "-o", "%T"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .unwrap_or_default();
        match state.as_str() {
            "RUNNING" => return Ok(anchor),
            "PENDING" | "CONFIGURING" => {}
            other => {
                return Err(refused(format!(
                    "job {} is {}, not running",
                    anchor.id(),
                    if other.is_empty() { "gone" } else { other }
                )))
            }
        }
        if waited >= wait {
            return Err(refused(format!(
                "job {} did not start within {wait} seconds",
                anchor.id()
            )));
        }
        if let Some(code) = stop() {
            return Err(Fail::new(
                code,
                "interrupted while waiting for the admission anchor",
            ));
        }
        std::thread::sleep(Duration::from_secs(poll));
        waited += poll;
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_job_id_of_parsable_output() {
        assert_eq!(super::parsable_id("123\n").as_deref(), Some("123"));
        assert_eq!(super::parsable_id("456;snellius\n").as_deref(), Some("456"));
        assert_eq!(super::parsable_id(""), None);
        assert_eq!(super::parsable_id("012"), None);
        assert_eq!(super::parsable_id("Submitted batch job 7"), None);
    }
}
