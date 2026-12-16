//! `exec force-flags`: the lines of a build list that force a reinstall, the
//! commit that put each flag there, and a reminder to its author.
//!
//! A forced line rebuilds its module on every run, so a flag left behind
//! after the install it was meant for replaces a working module each time.
//! The check names every such line with the commit and author `git blame`
//! records for it. With `--sendmail` it also writes to that author.

use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};

/// The words that make EasyBuild reinstall a module it already has.
const FORCE: [&str; 3] = ["-f", "--force", "-force"];

/// A list line that forces a reinstall: its number, counted from 1, and its text.
#[derive(Debug, PartialEq, Eq)]
pub struct Forced {
    /// The line's number in the list, counted from 1.
    pub line: usize,
    /// The line, trimmed.
    pub text: String,
}

/// Every line of `text` that holds a force flag among its words. Blank lines
/// and comments are skipped as the list parser skips them. A line the parser
/// cannot split is split at blanks, so a quoting mistake cannot hide a flag.
pub fn forced(text: &str) -> Vec<Forced> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let mut out = Vec::new();
    for (i, l) in text.lines().enumerate() {
        let t = l.trim();
        if t.is_empty() || t.starts_with('#') {
            continue;
        }
        let words = crate::util::split_args(t)
            .unwrap_or_else(|_| t.split_whitespace().map(str::to_string).collect());
        if words.iter().skip(1).any(|w| FORCE.contains(&w.as_str())) {
            out.push(Forced {
                line: i + 1,
                text: t.to_string(),
            });
        }
    }
    out
}

/// The commit and author address of one line, from `git blame --porcelain`.
#[derive(Debug, PartialEq, Eq)]
pub struct Blame {
    /// The commit that last changed the line.
    pub commit: String,
    /// The address of that commit's author.
    pub email: String,
}

/// The first record of porcelain blame output.
pub fn parse_blame(out: &str) -> Option<Blame> {
    let mut lines = out.lines();
    let commit = lines.next()?.split_whitespace().next()?;
    if commit.len() < 40 || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let email = lines
        .take_while(|l| !l.starts_with('\t'))
        .find_map(|l| l.strip_prefix("author-mail "))?
        .trim()
        .trim_start_matches('<')
        .trim_end_matches('>');
    Some(Blame {
        commit: commit.to_string(),
        email: email.to_string(),
    })
}

/// Whether `email` is a plain mailbox: no blank, no leading dash, nothing a
/// mail program could read as an option, a header or a second recipient.
pub fn plain_mailbox(email: &str) -> bool {
    let Some((local, domain)) = email.split_once('@') else {
        return false;
    };
    let labels: Vec<&str> = domain.split('.').collect();
    !local.is_empty()
        && !email.starts_with('-')
        && local
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._%+-".contains(&b))
        && labels.len() >= 2
        && labels
            .iter()
            .all(|l| !l.is_empty() && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
}

/// The reminder sent to the author of a forced line.
pub fn message(to: &str, blame: &Blame, f: &Forced) -> String {
    format!(
        "To: {to}\nSubject: Jenkins, warning\n\n\
         Hi there!\n\n\
         I see that you have added a \"force\" flag to the build list. Please, do not \
         forget to remove it after the installation is finished. Otherwise I may \
         accidentally break the software stack.\n\n\
         Here is some info I extracted from git:\n\
         Commit: {}\nEmail:  {to}\nLine:   {}\n\n\
         Yours sincerely,\nJenkins\n",
        blame.commit, f.text
    )
}

fn blame(git: &Path, repo: &Path, list: &Path, line: usize) -> Result<Blame, String> {
    let out = Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["blame", "--porcelain", "-L"])
        .arg(format!("{line},{line}"))
        .arg("--")
        .arg(list)
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run {}: {e}", git.display()))?;
    if !out.status.success() {
        return Err(format!(
            "git blame: {}: {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    parse_blame(&String::from_utf8_lossy(&out.stdout))
        .ok_or_else(|| "git blame: no commit and author in its output".into())
}

fn send(sendmail: &Path, to: &str, text: &str) -> Result<(), String> {
    let mut child = Command::new(sendmail)
        .args(["-oi", "--", to])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .map_err(|e| format!("cannot run {}: {e}", sendmail.display()))?;
    let wrote = child
        .stdin
        .take()
        .map(|mut s| s.write_all(text.as_bytes()))
        .unwrap_or(Ok(()));
    let status = child
        .wait()
        .map_err(|e| format!("{}: {e}", sendmail.display()))?;
    wrote.map_err(|e| format!("{}: {e}", sendmail.display()))?;
    if !status.success() {
        return Err(format!("{}: {status}", sendmail.display()));
    }
    Ok(())
}

/// `exec force-flags`. Status 0 when no line is forced or every forced line's
/// author was reminded (or no reminder was asked for), 1 when a reminder could
/// not be sent or the list cannot be read, 2 when a program is not named by
/// its absolute path.
pub fn main(git: &Path, sendmail: Option<&Path>, repo: &Path, list: &Path) -> i32 {
    for p in std::iter::once(git).chain(sendmail) {
        if !p.is_absolute() {
            eprintln!(
                "force-flags: {}: not an absolute path; no program is looked up on PATH",
                p.display()
            );
            return 2;
        }
    }
    let text = match crate::util::read_text_file(list) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("force-flags: cannot read {}: {e}", list.display());
            return 1;
        }
    };
    let found = forced(&text);
    if found.is_empty() {
        println!(
            "force-flags: {}: no line forces a reinstall",
            list.display()
        );
        return 0;
    }
    let mut rc = 0;
    for f in &found {
        println!("force-flags: {}:{}: {}", list.display(), f.line, f.text);
        let b = match blame(git, repo, list, f.line) {
            Ok(b) => b,
            Err(e) => {
                println!("  {e}");
                rc = rc.max(i32::from(sendmail.is_some()));
                continue;
            }
        };
        println!("  commit {} by {}", b.commit, b.email);
        let Some(sendmail) = sendmail else { continue };
        if b.commit.bytes().all(|c| c == b'0') {
            println!("  not committed yet: no reminder");
        } else if !plain_mailbox(&b.email) {
            println!("  not a plain mailbox: no reminder");
            rc = 1;
        } else {
            match send(sendmail, &b.email, &message(&b.email, &b, f)) {
                Ok(()) => println!("  reminder sent"),
                Err(e) => {
                    println!("  reminder not sent: {e}");
                    rc = 1;
                }
            }
        }
    }
    rc
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_spelling_of_force_is_found_and_comments_are_not() {
        let text = "# a -f comment\n\nA-1.eb\nB-1.eb -f\nC-1.eb --force --hooks=x\n  D-1.eb -force\nE-1.eb --rebuild\nF-1.eb 'unclosed -f\n";
        let lines: Vec<usize> = forced(text).iter().map(|f| f.line).collect();
        assert_eq!(lines, [4, 5, 6, 8]);
        assert_eq!(forced(text)[1].text, "C-1.eb --force --hooks=x");
    }

    #[test]
    fn a_force_named_easyconfig_or_a_flag_value_is_not_a_flag() {
        assert!(forced("-f\nX-1.eb --amend=-f\nY-1.eb --from-pr=1\n").is_empty());
    }

    #[test]
    fn porcelain_blame_gives_the_commit_and_the_author_address() {
        let out = "0123456789abcdef0123456789abcdef01234567 4 4 1\nauthor A\nauthor-mail <a.b@example.org>\nauthor-time 1\nfilename x\n\tB-1.eb -f\n";
        assert_eq!(
            parse_blame(out),
            Some(Blame {
                commit: "0123456789abcdef0123456789abcdef01234567".into(),
                email: "a.b@example.org".into()
            })
        );
        assert_eq!(parse_blame("not a record\n"), None);
    }

    #[test]
    fn only_a_plain_mailbox_is_written_to() {
        assert!(plain_mailbox("a.b+c@mail.example.org"));
        for bad in [
            "-oQ@example.org",
            "a b@example.org",
            "a@localhost",
            "a@example..org",
            "a,b@example.org",
            "a@example.org\nBcc: c@example.org",
            "not.committed.yet",
            "",
        ] {
            assert!(!plain_mailbox(bad), "{bad:?}");
        }
    }
}
