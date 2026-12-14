//! `exec licence-apply` against real trees: the cases of the shell
//! driver's test suite, with the test user's own group for a group that can
//! be set and a group it is not in for one that cannot.
#![allow(clippy::disallowed_methods)]

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const NBO_RECIPE: &str = "name = 'NBO'\nversion = '7.0.10'\n\ntoolchain = {'name': 'GCC', 'version': '14.2.0'}\n\npatches = [\n    'NBO-%(version)s_make.patch',\n]\n";

fn own_gid() -> u32 {
    // SAFETY: getegid cannot fail.
    unsafe { libc::getegid() }
}

/// A group the test user is not in, so setting it fails.
fn foreign_gid() -> u32 {
    // SAFETY: geteuid cannot fail.
    assert_ne!(
        unsafe { libc::geteuid() },
        0,
        "these tests need a user that is not root"
    );
    let mut groups = vec![0 as libc::gid_t; 4096];
    // SAFETY: the buffer holds as many entries as its length says.
    let n = unsafe { libc::getgroups(groups.len() as i32, groups.as_mut_ptr()) };
    let mine: Vec<u32> = groups[..n.max(0) as usize].to_vec();
    (1..60000)
        .find(|g| *g != own_gid() && !mine.contains(g))
        .unwrap()
}

struct T {
    dir: tempfile::TempDir,
    gid: u32,
}

impl T {
    fn new() -> T {
        T {
            dir: tempfile::tempdir().unwrap(),
            gid: own_gid(),
        }
    }
    fn root(&self) -> PathBuf {
        self.dir.path().join("software")
    }
    fn logs(&self) -> PathBuf {
        self.dir.path().join("logs")
    }
    /// Make each directory under the root, everything 0755.
    fn tree(&self, dirs: &[&str]) {
        std::fs::create_dir_all(self.root()).unwrap();
        for d in dirs {
            std::fs::create_dir_all(self.root().join(d)).unwrap();
        }
        std::fs::create_dir_all(self.logs()).unwrap();
        chmod_r(&self.root(), 0o755);
    }
    fn recipe(&self, file: &str, text: &str) -> PathBuf {
        let d = self.dir.path().join("recipes");
        std::fs::create_dir_all(&d).unwrap();
        let p = d.join(file);
        std::fs::write(&p, text).unwrap();
        p
    }
    /// The step for `easyconfig` with `extra` arguments, the groups VASP6,
    /// VASP5, NBO and NBO7 and the threshold VASP6=6.6.1; `vasp6_gid` is
    /// VASP6's group.
    fn apply(&self, easyconfig: &str, vasp6_gid: u32, extra: &[&str]) -> Output {
        let g = self.gid;
        let mut c = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"));
        c.args(["exec", "licence-apply"])
            .arg(format!("--easyconfig={easyconfig}"))
            .arg(format!("--log-dir={}", self.logs().display()))
            .arg(format!("--stem={}", easyconfig.trim_end_matches(".eb")))
            .args([
                "--licensed=NBO",
                "--licensed=NBO7",
                "--licensed=VASP5",
                "--licensed=VASP6",
            ])
            .arg(format!("--group=NBO=nbo7:{g}"))
            .arg(format!("--group=NBO7=nbo7:{g}"))
            .arg(format!("--group=VASP5=vasp52:{g}"))
            .arg(format!("--group=VASP6=vasp6:{vasp6_gid}"))
            .arg("--below=VASP6=6.6.1")
            .args(extra);
        if !extra.iter().any(|a| a.starts_with("--status=")) {
            c.arg("--status=success");
        }
        c.env_clear()
            .env("EASYBUILD_INSTALLPATH_SOFTWARE", self.root());
        c.output().unwrap()
    }
    fn other(&self, rel: &str) -> String {
        other(&self.root().join(rel))
    }
}

fn chmod_r(p: &Path, mode: u32) {
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(mode)).unwrap();
    if p.is_dir() {
        for e in std::fs::read_dir(p).unwrap() {
            chmod_r(&e.unwrap().path(), mode);
        }
    }
}

fn other(p: &Path) -> String {
    let m = std::fs::symlink_metadata(p).unwrap().mode();
    let b = |bit: u32, c: char| if m & bit != 0 { c } else { '-' };
    [b(4, 'r'), b(2, 'w'), b(1, 'x')].iter().collect()
}

fn out(o: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    )
}

#[test]
fn a_group_line_restricts_the_directory_its_recipe_declares() {
    let t = T::new();
    t.tree(&[
        "NBO/7.0.10-GCC-14.2.0",
        "GROMACS/2025.2-foss-2025a",
        "Python/3.13.1-GCCcore-14.2.0",
    ]);
    let r = t.recipe("NBO7-7.0.10-GCC-14.2.0.eb", NBO_RECIPE);
    let o = t.apply(
        "NBO7-7.0.10-GCC-14.2.0.eb",
        t.gid,
        &[&format!("--recipe={}", r.display())],
    );
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(other(&t.root()), "r-x");
    assert_eq!(t.other("GROMACS"), "r-x");
    assert_eq!(t.other("Python"), "r-x");
    assert_eq!(t.other("NBO"), "---");
    assert_eq!(t.other("NBO/7.0.10-GCC-14.2.0"), "---");
    let m = std::fs::metadata(t.root().join("NBO/7.0.10-GCC-14.2.0")).unwrap();
    assert_eq!(m.gid(), t.gid);
}

#[test]
fn an_exempt_line_is_left_open_beside_a_restricted_one() {
    let t = T::new();
    t.tree(&["VASP6/6.5.1-foss-2025a", "VASP6/6.6.1-foss-2025a"]);
    let o = t.apply("VASP6-6.6.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a"), "r-x");
    assert_eq!(
        t.other("VASP6/6.5.1-foss-2025a"),
        "r-x",
        "an exempt line changes nothing else"
    );

    // Below the threshold, with an exempt version beside it: the parent
    // keeps traversal and nothing more.
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6"), "--x");
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a"), "r-x");
    assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "---");
}

#[test]
fn below_the_threshold_with_nothing_exempt_the_parent_closes() {
    let t = T::new();
    t.tree(&["VASP6/6.5.1-foss-2025a"]);
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6"), "---");
}

#[test]
fn a_group_that_cannot_be_set_fails_the_line() {
    let t = T::new();
    t.tree(&["VASP6/6.5.1-foss-2025a"]);
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", foreign_gid(), &[]);
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("licence: FAILED: chgrp to vasp6 failed on 6.5.1-foss-2025a"),
        "{}",
        out(&o)
    );
    // The modes are still taken away.
    assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "---");
}

#[test]
fn a_patch_level_at_the_threshold_is_exempt_and_unlicensed_software_untouched() {
    let t = T::new();
    t.tree(&["VASP6/6.6.1.pl2-foss-2025a", "GROMACS/2025.2-foss-2025a"]);
    let o = t.apply("VASP6-6.6.1.pl2-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6/6.6.1.pl2-foss-2025a"), "r-x");
    let o = t.apply("GROMACS-2025.2-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert!(
        out(&o).contains("GROMACS is not licensed software"),
        "{}",
        out(&o)
    );
    assert_eq!(t.other("GROMACS"), "r-x");
    assert_eq!(t.other("GROMACS/2025.2-foss-2025a"), "r-x");
}

#[test]
fn a_group_line_without_a_software_root_changes_nothing() {
    let t = T::new();
    t.tree(&["VASP6/6.5.1-foss-2025a"]);
    let o = Command::new(env!("CARGO_BIN_EXE_eb-pipeline"))
        .args([
            "exec",
            "licence-apply",
            "--easyconfig=VASP6-6.5.1-foss-2025a.eb",
            "--status=success",
            "--stem=VASP6-6.5.1-foss-2025a",
            "--licensed=VASP6",
        ])
        .arg(format!("--log-dir={}", t.logs().display()))
        .arg(format!("--group=VASP6=vasp6:{}", t.gid))
        .env_clear()
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("cannot tell which directory to restrict"),
        "{}",
        out(&o)
    );
    assert!(out(&o).contains("licence: FAILED: licensed, could not tell which directory"));
    assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "r-x");
}

#[test]
fn a_reordered_versionsuffix_is_found_by_its_version() {
    let t = T::new();
    t.tree(&[
        "VASP6/6.4.3-foss-2024a-VASPsol-VTST",
        "GROMACS/2025.2-foss-2025a",
    ]);
    let o = t.apply("VASP6-6.4.3-VASPsol-VTST-foss-2024a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert!(!out(&o).contains("licence:"), "{}", out(&o));
    assert_eq!(t.other("VASP6/6.4.3-foss-2024a-VASPsol-VTST"), "---");
    assert_eq!(t.other("GROMACS"), "r-x");
}

#[test]
fn a_licensed_line_that_restricts_nothing_fails() {
    let t = T::new();
    t.tree(&["VASP6/6.6.1-foss-2025a", "GROMACS/2025.2-foss-2025a"]);
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("nothing under VASP6 was restricted"),
        "{}",
        out(&o)
    );
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a"), "r-x");
    assert_eq!(t.other("GROMACS"), "r-x");
}

#[test]
fn the_wrong_build_is_loud_and_the_right_one_quiet() {
    let t = T::new();
    t.tree(&["NBO7/7.0-i4", "NBO/7.0.11-GCC-14.2.0"]);
    let o = t.apply("NBO7-7.0.11-GCC-14.2.0.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("version 7.0.11 not found under NBO7"),
        "{}",
        out(&o)
    );

    let t = T::new();
    t.tree(&["VASP6/6.5.1-foss-2024a"]);
    let r = t.recipe(
        "VASP6-6.5.1-foss-2025a.eb",
        "name = 'VASP6'\nversion = '6.5.1'\ntoolchain = {'name': 'foss', 'version': '2025a'}\n",
    );
    let recipe = format!("--recipe={}", r.display());
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &[&recipe]);
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("6.5.1-foss-2025a not found under VASP6"),
        "{}",
        out(&o)
    );

    t.tree(&["VASP6/6.5.1-foss-2025a"]);
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &[&recipe]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "---");
}

#[test]
fn a_line_that_did_not_install_reports_no_licence_failure() {
    let t = T::new();
    t.tree(&["VASP6/6.5.1-foss-2025a"]);
    let o = t.apply("VASP6-6.5.2-foss-2025a.eb", t.gid, &["--status=failed"]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert!(!out(&o).contains("licence:"), "{}", out(&o));
    // What a failed build left is still restricted.
    assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "---");
}

#[test]
fn a_declared_name_of_other_licensed_software_is_refused() {
    let t = T::new();
    t.tree(&[
        "VASP5/6.5.2-foss-2025a",
        "VASP5/5.4.4.pl2-foss-2020a",
        "VASP6/6.5.1-foss-2025a",
    ]);
    // VASP5's group is another one than VASP6's.
    let r = t.recipe(
        "VASP6-6.5.2-foss-2025a.eb",
        "name = 'VASP5'\nversion = '6.5.2'\n",
    );
    let o = t.apply(
        "VASP6-6.5.2-foss-2025a.eb",
        foreign_gid(),
        &[&format!("--recipe={}", r.display())],
    );
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("not this software's directory"),
        "{}",
        out(&o)
    );
    assert_eq!(t.other("VASP5"), "r-x");
    assert_eq!(t.other("VASP5/5.4.4.pl2-foss-2020a"), "r-x");

    for bad in ["../outside", "/etc", "..", "a b"] {
        let r = t.recipe("probe.eb", &format!("name = '{bad}'\n"));
        let o = t.apply(
            "VASP6-6.5.1-foss-2025a.eb",
            t.gid,
            &[&format!("--recipe={}", r.display())],
        );
        assert_eq!(o.status.code(), Some(1), "{bad}: {}", out(&o));
        assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "r-x", "{bad}");
    }
}

#[test]
fn build_logs_close_on_both_paths() {
    let t = T::new();
    t.tree(&[
        "VASP6/6.5.1-foss-2025a/easybuild",
        "VASP6/6.6.1-foss-2025a/easybuild",
    ]);
    let o = t.apply("VASP6-6.6.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a/easybuild"), "---");
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a"), "r-x");

    let t = T::new();
    t.tree(&[
        "VASP6/6.5.1-foss-2025a/easybuild",
        "VASP6/6.6.1-foss-2025a/easybuild",
    ]);
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a/easybuild"), "---");
    assert_eq!(t.other("VASP6/6.6.1-foss-2025a"), "r-x");
    assert_eq!(t.other("VASP6/6.5.1-foss-2025a"), "---");
}

#[test]
fn the_lines_logs_close_and_others_stay() {
    let t = T::new();
    t.tree(&["VASP6/6.6.1-foss-2025a"]);
    let logs = t.logs();
    for f in [
        "VASP6-6.6.1-foss-2025a.stdout.log",
        "VASP6-6.6.1-foss-2025a.probe.log",
        "GROMACS-2025.2-foss-2025a.stdout.log",
    ] {
        std::fs::write(logs.join(f), "x").unwrap();
        std::fs::set_permissions(logs.join(f), std::fs::Permissions::from_mode(0o644)).unwrap();
    }
    let keep = logs.join("easybuild-logs/VASP6-6.6.1-foss-2025a");
    std::fs::create_dir_all(&keep).unwrap();
    std::fs::write(keep.join("easybuild.log"), "x").unwrap();
    chmod_r(&logs.join("easybuild-logs"), 0o755);
    let o = t.apply("VASP6-6.6.1-foss-2025a.eb", t.gid, &[]);
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(
        other(&logs.join("VASP6-6.6.1-foss-2025a.stdout.log")),
        "---"
    );
    assert_eq!(other(&logs.join("VASP6-6.6.1-foss-2025a.probe.log")), "---");
    assert_eq!(other(&keep.join("easybuild.log")), "---");
    assert_eq!(
        other(&logs.join("GROMACS-2025.2-foss-2025a.stdout.log")),
        "r--"
    );
    let m = std::fs::metadata(logs.join("VASP6-6.6.1-foss-2025a.stdout.log")).unwrap();
    assert_eq!(m.mode() & 0o040, 0o040, "the group keeps read");
}

#[test]
fn an_installpath_software_line_is_restricted_in_its_own_tree() {
    let t = T::new();
    t.tree(&["GROMACS/2026.4-foss-2026.1"]);
    let noarch = t.dir.path().join("noarch");
    std::fs::create_dir_all(noarch.join("NBO/7.0.10-GCC-14.2.0")).unwrap();
    chmod_r(&noarch, 0o755);
    let r = t.recipe("NBO7-7.0.10-GCC-14.2.0.eb", NBO_RECIPE);
    let o = t.apply(
        "NBO7-7.0.10-GCC-14.2.0.eb",
        t.gid,
        &[
            &format!("--recipe={}", r.display()),
            &format!("--line-option=--installpath-software={}/", noarch.display()),
            &format!(
                "--line-option=--installpath-modules={}/modules",
                noarch.display()
            ),
        ],
    );
    assert_eq!(o.status.code(), Some(0), "{}", out(&o));
    assert_eq!(other(&noarch.join("NBO/7.0.10-GCC-14.2.0")), "---");
    assert_eq!(t.other("GROMACS"), "r-x");
}

#[test]
fn licensed_software_with_nothing_restricting_it_is_refused() {
    let t = T::new();
    t.tree(&["ANSYS/2026R1"]);
    let o = t.apply("ANSYS-2026R1.eb", t.gid, &["--licensed=ANSYS"]);
    assert_eq!(o.status.code(), Some(1), "{}", out(&o));
    assert!(
        out(&o).contains("licence: REFUSED: licensed software with nothing restricting it"),
        "{}",
        out(&o)
    );
    assert_eq!(t.other("ANSYS/2026R1"), "r-x");
}

#[test]
fn arguments_it_cannot_use_exit_78() {
    let t = T::new();
    t.tree(&[]);
    let o = t.apply("VASP6-6.5.1-foss-2025a.eb", t.gid, &["--group=VASP6=vasp6"]);
    assert_eq!(o.status.code(), Some(78), "{}", out(&o));
}
