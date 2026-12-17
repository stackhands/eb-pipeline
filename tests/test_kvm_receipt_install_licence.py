"""Black-box CLI tests for KVM guests, admission receipts, install, and licences.

Ports the Rust contracts in:
- tests/exec_kvm.rs (the socket_helper re-exec is the virtiofsd stand-in below)
- tests/exec_receipt.rs
- tests/install.rs
- tests/licence.rs
"""

from __future__ import annotations

import hashlib
import io
import json
import lzma
import os
import signal
import stat
import subprocess
import tarfile
from pathlib import Path

from helpers import bin_path, clean_env, run_bin, write_exec

SPEC = '{"schema":"eb-pipeline-guest-job-1","cwd":"/","argv":["/bin/true"]}'
NBO_RECIPE = (
    "name = 'NBO'\n"
    "version = '7.0.10'\n"
    "\n"
    "toolchain = {'name': 'GCC', 'version': '14.2.0'}\n"
    "\n"
    "patches = [\n"
    "    'NBO-%(version)s_make.patch',\n"
    "]\n"
)

QEMU = r"""#!/bin/sh
for a; do echo "$a"; done > "$QEMU_ARGS"
echo "$LD_LIBRARY_PATH $QEMU_MODULE_DIR" > "$QEMU_ARGS.env"
for a; do case $a in file:*status) echo "KB_EXIT=${CODE:-0}" > "${a#file:}";; esac; done
[ -n "$SLEEP" ] && exec sleep "$SLEEP"
exit 0
"""

QEMU_INITRD = r"""#!/bin/sh
prev=
for a; do [ "$prev" = -initrd ] && cp "$a" "$QEMU_ARGS.cpio"; prev=$a; done
for a; do echo "$a"; done > "$QEMU_ARGS"
for a; do case $a in file:*status) echo "KB_EXIT=${CODE:-0}" > "${a#file:}";; esac; done
exit 0
"""

SLEEP_QEMU = r"""#!/bin/sh
[ -n "$SLEEP" ] && exec sleep "$SLEEP"
exit 0
"""

VIRTIOFSD = r"""#!/bin/sh
s=
for a; do
  case $a in
    --socket-path=*) s=${a#--socket-path=} ;;
  esac
done
echo "$*" >> "$EB_KVM_TEST_CALLS"
EB_KVM_SOCK=$s exec python3 -c 'import os,socket,time
sock=socket.socket(socket.AF_UNIX)
sock.bind(os.environ["EB_KVM_SOCK"])
while True:
    time.sleep(3600)
'
"""


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def other_bits(path: Path) -> str:
    mode = path.lstat().st_mode
    return "".join(ch if mode & bit else "-" for bit, ch in ((4, "r"), (2, "w"), (1, "x")))


def chmod_tree(path: Path, mode: int) -> None:
    os.chmod(path, mode)
    if path.is_dir():
        for child in path.iterdir():
            chmod_tree(child, mode)


def combined(proc: subprocess.CompletedProcess[str]) -> str:
    return (proc.stdout or "") + (proc.stderr or "")


def _kill_group(pid: int) -> None:
    try:
        os.killpg(pid, signal.SIGKILL)
    except OSError:
        pass


def run_grouped(args: list[str], env: dict[str, str | None], timeout: float = 30.0):
    """Run eb-pipeline in its own session and reap every child it leaves behind."""
    cmd = [os.fspath(bin_path("eb-pipeline")), *(os.fspath(arg) for arg in args)]
    proc = subprocess.Popen(
        cmd,
        env=clean_env(env, strip_eessi=True, strip_pipeline_vars=True),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        _kill_group(proc.pid)
        proc.wait(timeout=5)
        raise
    finally:
        if proc.poll() is None:
            _kill_group(proc.pid)
            proc.wait(timeout=5)
    _kill_group(proc.pid)
    return subprocess.CompletedProcess(cmd, proc.returncode, stdout, stderr)


def run_clear(args: list[str], env: dict[str, str], timeout: float = 30.0):
    cmd = [os.fspath(bin_path("eb-pipeline")), *(os.fspath(arg) for arg in args)]
    return subprocess.run(
        cmd,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def static_elf() -> bytes:
    elf = bytearray(64 + 56)
    elf[0:6] = b"\x7fELF\x02\x01"
    elf[32] = 64
    elf[54] = 56
    elf[56] = 1
    elf[64] = 1
    return bytes(elf)


class Guest:
    def __init__(self, directory: Path, qemu: str) -> None:
        self.dir = directory
        for sub in ("rt/libexec", "rt/guest", "run", "rw", "ro", "logs", "arch"):
            (directory / sub).mkdir(parents=True, exist_ok=True)
        (directory / "kvm").write_bytes(b"")
        write_exec(directory / "rt" / "libexec" / "virtiofsd", VIRTIOFSD)
        write_exec(directory / "rt" / "libexec" / "qemu-kvm", qemu)
        write_exec(directory / "rw" / "job.sh", "#!/bin/sh\n")

    def p(self, rel: str) -> Path:
        return self.dir / rel

    def base_args(self, skip: set[str] | None = None) -> list[str]:
        skip = skip or set()
        args = ["exec", "kvm"]
        if "--receipt-digest" not in skip:
            args.extend(["--receipt-digest", "b" * 64])
        if "--kvm-device" not in skip:
            args.extend(["--kvm-device", str(self.p("kvm"))])
        args.extend(
            [
                "--runtime-root",
                str(self.p("rt")),
                "--ro",
                str(self.p("ro")),
                "--rw",
                str(self.p("rw")),
                "--logdir",
                str(self.p("logs")),
            ]
        )
        return args

    def run(self, args: list[str], env: dict[str, str | None] | None = None, timeout: float = 30.0):
        merged: dict[str, str | None] = {
            "XDG_RUNTIME_DIR": str(self.p("run")),
            "EB_KVM_TEST_CALLS": str(self.p("calls")),
            "QEMU_ARGS": str(self.p("qemu-args")),
            "KB_CPU": None,
            "KB_RUNTIME_ROOT": None,
        }
        if env:
            merged.update(env)
        return run_grouped(args, merged, timeout=timeout)


def test_the_guest_exit_status_is_the_job_status(tmp_path: Path) -> None:
    guest = Guest(tmp_path, QEMU)
    arch = guest.p("arch").resolve(strict=True)
    out = guest.run(
        guest.base_args() + ["--site-arch", str(arch), str(guest.p("rw/job.sh"))],
        {"CODE": "7"},
    )
    assert out.returncode == 7, out.stderr
    assert "kvm-job: exit 7 (logs:" in out.stderr
    lines = guest.p("qemu-args").read_text(encoding="utf-8").splitlines()
    append = lines[lines.index("-append") + 1]
    rw = guest.p("rw").resolve(strict=True)
    ro = guest.p("ro").resolve(strict=True)
    assert f"kb.admission={'b' * 64}" in append
    assert f"kb.share=s1:ro:{ro}" in append
    assert f"kb.share=s2:rw:{rw}" in append
    assert f"kb.job={rw}/job.sh" in append
    assert f"kb.home={rw}" in append
    assert " kb.arch=" in append
    assert "-nic" in lines and "none" in lines
    assert any(line.endswith(",enforce") for line in lines)
    rt = guest.p("rt").resolve(strict=True)
    assert guest.p("qemu-args.env").read_text(encoding="utf-8").strip() == (
        f"{rt}/lib {rt}/lib/qemu-modules"
    )
    calls = guest.p("calls").read_text(encoding="utf-8")
    call_lines = calls.splitlines()
    assert len(call_lines) == 3, calls
    assert "--readonly" in call_lines[0]
    assert all("--posix-acl" in line for line in call_lines)
    assert "--readonly" not in call_lines[2]
    info = guest.p("logs/run-info.txt").read_text(encoding="utf-8")
    assert "qemu_exit=0 job_exit=7" in info
    assert list(guest.p("run").iterdir()) == []


def test_no_status_from_the_guest_is_125_and_a_timeout_is_124(tmp_path: Path) -> None:
    guest = Guest(tmp_path, SLEEP_QEMU)
    out = guest.run(guest.base_args() + [str(guest.p("rw/job.sh"))])
    assert out.returncode == 125, out.stderr
    out = guest.run(
        guest.base_args() + ["--timeout", "1", str(guest.p("rw/job.sh"))],
        {"SLEEP": "30"},
        timeout=20,
    )
    assert out.returncode == 124, out.stderr


def test_unsafe_requests_are_refused_before_a_guest_starts(tmp_path: Path) -> None:
    guest = Guest(tmp_path, QEMU)
    job = str(guest.p("rw/job.sh"))
    outside = guest.p("logs/elsewhere.sh")
    write_exec(outside, "#!/bin/sh\n")
    comma = guest.p("a,b")
    comma.mkdir(parents=True, exist_ok=True)
    link = guest.p("arch-link")
    os.symlink(guest.p("arch"), link)
    cases: list[tuple[list[str], str]] = [
        (["--cpu", "Icelake-Server-v7", job], ",enforce"),
        (["--cpu", "host,enforce", job], "passthrough"),
        (["--kvm-device", str(guest.p("no-kvm")), job], "refusing to fall back to TCG"),
        (["--root", str(guest.p("rw")), str(outside)], "not inside a shared directory"),
        (["--ro", str(comma), job], "unsupported character"),
        (["--site-arch", str(link), job], "not a physical directory"),
        ([], "no job script given"),
    ]
    for extra, want in cases:
        args = guest.base_args(skip={"--kvm-device"})
        args.extend(extra)
        if not extra or extra[0] != "--kvm-device":
            args.extend(["--kvm-device", str(guest.p("kvm"))])
        out = guest.run(args)
        assert out.returncode == 2, f"{want}: {out.stderr}"
        assert want in out.stderr, f"{want}: {out.stderr}"
    out = guest.run(
        guest.base_args(skip={"--receipt-digest"})
        + ["--receipt-digest", "XYZ", job]
    )
    assert out.returncode == 2
    assert "invalid admission receipt digest" in out.stderr
    assert not guest.p("qemu-args").exists()


def test_a_kernel_command_line_too_long_is_refused_with_its_parts(tmp_path: Path) -> None:
    guest = Guest(tmp_path, QEMU)
    args = guest.base_args()
    for index in range(40):
        share = guest.p(f"share-with-a-rather-long-name-{index:02d}")
        share.mkdir(parents=True, exist_ok=True)
        args.extend(["--ro", str(share)])
    args.append(str(guest.p("rw/job.sh")))
    out = guest.run(args)
    assert out.returncode == 2, out.stderr
    assert "kernel command line too long" in out.stderr
    assert "kvm-job: cmdline" in out.stderr
    assert not guest.p("qemu-args").exists()


def test_an_own_init_boots_from_an_initramfs_built_at_launch(tmp_path: Path) -> None:
    guest = Guest(tmp_path, QEMU_INITRD)
    (guest.p("rt/guest/modules")).mkdir(parents=True, exist_ok=True)
    guest.p("rt/guest/modules/virtiofs.ko").write_text("V", encoding="utf-8")
    guest.p("rt/guest/modules/fuse.ko").write_text("F", encoding="utf-8")
    guest.p("init").write_bytes(static_elf())
    guest.p("rw/job.json").write_text(SPEC, encoding="utf-8")
    out = guest.run(
        guest.base_args()
        + [
            "--guest-init",
            str(guest.p("init")),
            "--guest-link",
            "/sw/eb=/opt/eb",
            "--guest-link",
            "/sw/arch=/opt/arch",
            str(guest.p("rw/job.json")),
        ],
        {"CODE": "3"},
    )
    assert out.returncode == 3, out.stderr
    lines = guest.p("qemu-args").read_text(encoding="utf-8").splitlines()
    append = lines[lines.index("-append") + 1]
    assert " kb.view=/sw kb.link=/sw/eb:/opt/eb kb.link=/sw/arch:/opt/arch" in append
    initrd = lines[lines.index("-initrd") + 1]
    assert initrd.endswith("/initramfs.cpio"), initrd
    cpio = guest.p("qemu-args.cpio").read_bytes()
    assert cpio.startswith(b"070701")
    assert b"fuse.ko\nvirtiofs.ko\n" in cpio
    assert b"init\x00" in cpio
    assert list(guest.p("run").iterdir()) == []


def test_an_own_init_needs_a_static_program_and_a_job_spec(tmp_path: Path) -> None:
    guest = Guest(tmp_path, QEMU_INITRD)
    guest.p("init").write_bytes(static_elf())
    guest.p("rw/job.json").write_text(SPEC, encoding="utf-8")
    cases: list[tuple[list[str], str]] = [
        (
            ["--guest-init", str(guest.p("rw/job.sh")), str(guest.p("rw/job.json"))],
            "not a static 64-bit ELF",
        ),
        (
            ["--guest-init", str(guest.p("init")), str(guest.p("rw/job.sh"))],
            "job.sh",
        ),
        (
            ["--guest-link", "/sw/a=/b", str(guest.p("rw/job.sh"))],
            "--guest-link needs --guest-init",
        ),
        (
            ["--guest-init", str(guest.p("init")), "--shell"],
            "runtime's own init",
        ),
        (
            [
                "--guest-init",
                str(guest.p("init")),
                "--guest-link",
                "/sw/a=/b",
                "--guest-link",
                "/other/c=/d",
                str(guest.p("rw/job.json")),
            ],
            "the view of the others",
        ),
        (
            [
                "--guest-init",
                str(guest.p("init")),
                "--guest-link",
                "/sw/a=/b:c",
                str(guest.p("rw/job.json")),
            ],
            "without ..",
        ),
    ]
    for args, want in cases:
        out = guest.run(guest.base_args() + args)
        assert out.returncode == 2, f"{args}: {out.stderr}"
        assert want in out.stderr, f"{args}: {out.stderr}"
    assert not guest.p("qemu-args").exists()


def test_a_guest_job_runs_its_checks_then_its_program(tmp_path: Path) -> None:
    directory = tmp_path.resolve(strict=True)

    def spec(checks: list[list[str]]) -> str:
        body = {
            "schema": "eb-pipeline-guest-job-1",
            "env": {"KB_T": "x"},
            "checks": checks,
            "mkdirs": [str(directory / "a" / "b")],
            "cwd": str(directory / "a"),
            "argv": ["/usr/bin/env"],
        }
        return json.dumps(body, separators=(",", ":"))

    (directory / "ok.json").write_text(spec([["/bin/true"]]), encoding="utf-8")
    out = run_bin("eb-pipeline", ["exec", "guest-job", str(directory / "ok.json")])
    assert out.returncode == 0, out.stderr
    assert any(line == "KB_T=x" for line in out.stdout.splitlines())
    assert (directory / "a" / "b").is_dir()
    (directory / "no.json").write_text(spec([["/bin/false"]]), encoding="utf-8")
    out = run_bin("eb-pipeline", ["exec", "guest-job", str(directory / "no.json")])
    assert out.returncode == 120, out.stderr
    assert out.stdout == ""


# ------------------------------------------------------------------ receipt


def test_a_receipt_frozen_on_the_host_admits_only_the_sealed_phase(tmp_path: Path) -> None:
    directory = tmp_path.resolve(strict=True)
    (directory / "list").write_text("x.eb\n", encoding="utf-8")
    (directory / "src").write_text("s\n", encoding="utf-8")
    context = {
        "argv": ["/bin/true", "a b"],
        "cluster": "c",
        "cpu_target": "t",
        "footprint_inodes": 5,
        "job_id": "7",
        "job_start": 9,
        "list_path": str(directory / "list"),
        "margin_inodes": 1,
        "prefix": "/sw",
        "source_paths": [str(directory / "src")],
    }
    (directory / "context.json").write_text(json.dumps(context), encoding="utf-8")
    out = run_bin(
        "eb-pipeline",
        [
            "exec",
            "receipt",
            "freeze",
            str(directory / "receipt.json"),
            str(directory / "context.json"),
        ],
    )
    assert out.returncode == 0, out.stderr
    digest = out.stdout.strip()
    assert len(digest) == 64
    (directory / "cmdline").write_text(f"quiet kb.admission={digest}\n", encoding="utf-8")

    def running(argv: list[str], job: str):
        return run_clear(
            [
                "exec",
                "receipt",
                "check-running",
                str(directory / "receipt.json"),
                str(directory / "cmdline"),
                str(directory / "context.json"),
                str(directory / "list"),
                "5",
                *argv,
            ],
            {
                "SLURM_JOB_START_TIME": "9",
                "SLURM_CLUSTER_NAME": "c",
                "EESSI_SOFTWARE_SUBDIR_OVERRIDE": "t",
                "SLURM_JOB_ID": job,
                "EESSI_SITE_SOFTWARE_PREFIX": "/sw",
            },
        )

    assert running(["/bin/true", "a b"], "7").returncode == 0
    refused = running(["/bin/true", "a b"], "8")
    assert refused.returncode == 2
    assert refused.stderr == "receipt: running-job_id\n"
    refused = running(["/bin/true", "--other"], "7")
    assert refused.stderr == "receipt: running-argv\n"
    out = run_bin(
        "eb-pipeline",
        [
            "exec",
            "receipt",
            "verify",
            str(directory / "receipt.json"),
            str(directory / "cmdline"),
            str(directory / "context.json"),
        ],
    )
    assert out.returncode == 0, out.stderr
    out = run_bin("eb-pipeline", ["exec", "receipt", "thaw"])
    assert out.returncode == 2
    assert out.stderr == "receipt: usage\n"


def test_a_guest_home_that_does_not_hold_is_120(tmp_path: Path) -> None:
    directory = tmp_path.resolve(strict=True)
    selected = {
        "guest_home": str(directory / "home"),
        "host_home": "/",
        "uid": 1,
        "job": "7",
        "mode": "0700",
        "host_home_readonly_required": True,
    }
    (directory / "selected.json").write_text(json.dumps(selected), encoding="utf-8")
    out = run_bin(
        "eb-pipeline",
        ["exec", "guest-home", str(directory / "selected.json"), str(directory / "verified.json")],
        env={"SLURM_JOB_ID": "7"},
    )
    assert out.returncode == 120
    assert out.stderr.startswith("guest home: ")
    assert not (directory / "verified.json").exists()


# ------------------------------------------------------------------ install


def program(version: str) -> str:
    return f'#!/bin/sh\necho "tool {version}"\n'


class World:
    def __init__(self, directory: Path, asset: bytes, digest: str, version: str) -> None:
        self.root = directory
        (directory / "assets").mkdir(parents=True, exist_ok=True)
        (directory / "assets" / "tool-asset").write_bytes(asset)
        self.site = directory / "site.toml"
        root = directory
        self.site.write_text(
            "schema_version = 1\n"
            'kind = "site"\n'
            "[site]\n"
            'name = "t"\n'
            "[scheduler]\n"
            'kind = "local"\n'
            "[[targets]]\n"
            'name = "cpu"\n'
            "[filesystems]\n"
            f'scratch = "{root}/s"\n'
            f'tmp = "{root}/t"\n'
            f'build_path = "{root}/b"\n'
            f'install_root = "{root}/i"\n'
            f'log_root = "{root}/l"\n'
            "[install]\n"
            f'root = "{root}/libexec"\n'
            f'asset_dir = "{root}/assets"\n'
            "[[install.tools]]\n"
            'name = "tool"\n'
            f'version = "{version}"\n'
            'url = "https://example.invalid/v1/tool-asset"\n'
            f'sha256 = "{digest}"\n',
            encoding="utf-8",
        )

    def installed(self) -> Path:
        return self.root / "libexec" / "tool" / "1.2.3" / "tool"

    def staging(self) -> Path:
        return self.root / "libexec" / "tool" / "1.2.3" / ".tool.new"


def ebp(world: World, args: list[str]):
    out = run_bin("eb-pipeline", ["install", "--site", str(world.site), *args])
    return out.returncode if out.returncode is not None else -1, out.stderr


def test_installs_a_pinned_program_once_and_verifies_it(tmp_path: Path) -> None:
    body = program("1.2.3")
    world = World(tmp_path, body.encode(), sha256_hex(body.encode()), "1.2.3")
    code, err = ebp(world, ["--verify"])
    assert code == 1, err
    assert "tool 1.2.3" in err
    code, err = ebp(world, [])
    assert code == 0, err
    assert "installed at" in err
    assert stat.S_IMODE(world.installed().stat().st_mode) & 0o777 == 0o755
    assert world.installed().read_text(encoding="utf-8") == body
    code, err = ebp(world, ["--verify"])
    assert code == 0, err
    code, err = ebp(world, [])
    assert code == 0, err
    assert "already at" in err


def test_a_download_without_its_pinned_digest_installs_nothing(tmp_path: Path) -> None:
    body = program("1.2.3")
    world = World(tmp_path, body.encode(), "0" * 64, "1.2.3")
    code, err = ebp(world, [])
    assert code == 1, err
    assert "not the pinned" in err
    assert not world.installed().exists()
    assert not world.staging().exists()


def test_a_program_that_reports_another_version_is_not_installed(tmp_path: Path) -> None:
    body = program("9.9.9")
    world = World(tmp_path, body.encode(), sha256_hex(body.encode()), "1.2.3")
    code, err = ebp(world, [])
    assert code == 1, err
    assert "not version 1.2.3" in err
    assert not world.installed().exists()
    assert not world.staging().exists()


def test_a_changed_install_is_replaced_and_a_link_is_not_trusted(tmp_path: Path) -> None:
    body = program("1.2.3")
    world = World(tmp_path, body.encode(), sha256_hex(body.encode()), "1.2.3")
    world.installed().parent.mkdir(parents=True, exist_ok=True)
    elsewhere = world.root / "elsewhere"
    elsewhere.write_text(body, encoding="utf-8")
    os.symlink(elsewhere, world.installed())
    code, err = ebp(world, ["--verify"])
    assert code == 1, err
    code, err = ebp(world, [])
    assert code == 0, err
    assert not world.installed().is_symlink()
    assert stat.S_ISREG(world.installed().lstat().st_mode)
    write_exec(world.installed(), "#!/bin/sh\necho tool 1.2.3 changed\n")
    code, err = ebp(world, ["--verify"])
    assert code == 1, err
    code, err = ebp(world, [])
    assert code == 0, err
    assert "installing it again" in err
    assert world.installed().read_text(encoding="utf-8") == body


def xz_tar(members: list[tuple[str, str]]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as archive:
        for name, body in members:
            data = body.encode()
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = 0o755
            info.mtime = 0
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            archive.addfile(info, io.BytesIO(data))
    return lzma.compress(buf.getvalue(), format=lzma.FORMAT_XZ)


def test_a_program_is_taken_out_of_a_tar_xz_asset(tmp_path: Path) -> None:
    body = program("1.2.3")
    asset = xz_tar([("pkg/README", "not the program\n"), ("pkg/tool", body)])
    world = World(tmp_path / "ok", asset, sha256_hex(asset), "1.2.3")
    world.site.write_text(
        world.site.read_text(encoding="utf-8")
        + f'member = "pkg/tool"\nprogram_sha256 = "{sha256_hex(body.encode())}"\n',
        encoding="utf-8",
    )
    code, err = ebp(world, [])
    assert code == 0, err
    assert world.installed().read_text(encoding="utf-8") == body
    code, err = ebp(world, ["--verify"])
    assert code == 0, err
    assert not any(
        entry.name.startswith(".install-work") for entry in (world.root / "libexec").iterdir()
    )
    missing = World(tmp_path / "missing", asset, sha256_hex(asset), "1.2.3")
    missing.site.write_text(
        missing.site.read_text(encoding="utf-8")
        + f'member = "pkg/other"\nprogram_sha256 = "{sha256_hex(body.encode())}"\n',
        encoding="utf-8",
    )
    code, err = ebp(missing, [])
    assert code == 1, err
    assert "has no pkg/other" in err
    assert not missing.installed().exists()


def test_check_refuses_a_pin_that_is_not_one(tmp_path: Path) -> None:
    body = program("1.2.3")
    world = World(tmp_path, body.encode(), "ABC", "1.2.3")
    text = world.site.read_text(encoding="utf-8").replace(
        "https://example.invalid/v1/tool-asset",
        "http://example.invalid/v1/tool-asset",
    )
    world.site.write_text(text + 'member = "../x"\n', encoding="utf-8")
    out = run_bin("eb-pipeline", ["check", "--site", str(world.site)])
    assert out.returncode == 2, out.stderr
    for want in (
        "not an https:// URL",
        "sha256: not 64",
        "member and program_sha256 go together",
    ):
        assert want in out.stderr, f"{want}: {out.stderr}"


def run_with_gate(world: World):
    listing = world.root / "list"
    listing.write_text("x-1.0.eb\n", encoding="utf-8")
    result = world.root / "result.json"
    out = run_bin(
        "eb-pipeline",
        [
            "run",
            "--target",
            "cpu",
            "--build-type",
            "production",
            "--dry-run",
            "--verify-install",
            "--site",
            str(world.site),
            "--list",
            str(listing),
            "--result",
            str(result),
        ],
    )
    return out.returncode if out.returncode is not None else -1, out.stderr, result


def test_run_with_verify_install_is_refused_before_it_starts_until_the_pins_hold(
    tmp_path: Path,
) -> None:
    body = program("1.2.3")
    world = World(tmp_path, body.encode(), sha256_hex(body.encode()), "1.2.3")
    code, err, result = run_with_gate(world)
    assert code == 78, err
    assert "install --verify exited 1; the run is refused" in err
    assert not result.exists()
    code, err = ebp(world, [])
    assert code == 0, err
    code, err, _result = run_with_gate(world)
    assert code != 78, err
    assert "the run is refused" not in err


# ------------------------------------------------------------------ licence


def foreign_gid() -> int:
    assert os.geteuid() != 0, "these tests need a user that is not root"
    mine = set(os.getgroups())
    mine.add(os.getegid())
    for gid in range(1, 60000):
        if gid not in mine:
            return gid
    raise AssertionError("no foreign group id")


class LicenceTree:
    def __init__(self, directory: Path) -> None:
        self.dir = directory
        self.gid = os.getegid()
        self.software = directory / "software"
        self.log_dir = directory / "logs"

    def tree(self, dirs: list[str]) -> None:
        self.software.mkdir(parents=True, exist_ok=True)
        for rel in dirs:
            (self.software / rel).mkdir(parents=True, exist_ok=True)
        self.log_dir.mkdir(parents=True, exist_ok=True)
        chmod_tree(self.software, 0o755)

    def recipe(self, name: str, text: str) -> Path:
        recipes = self.dir / "recipes"
        recipes.mkdir(parents=True, exist_ok=True)
        path = recipes / name
        path.write_text(text, encoding="utf-8")
        return path

    def apply(self, easyconfig: str, vasp6_gid: int, extra: list[str] | None = None):
        extra = extra or []
        gid = self.gid
        stem = easyconfig.removesuffix(".eb")
        args = [
            "exec",
            "licence-apply",
            f"--easyconfig={easyconfig}",
            f"--log-dir={self.log_dir}",
            f"--stem={stem}",
            "--licensed=NBO",
            "--licensed=NBO7",
            "--licensed=VASP5",
            "--licensed=VASP6",
            f"--group=NBO=nbo7:{gid}",
            f"--group=NBO7=nbo7:{gid}",
            f"--group=VASP5=vasp52:{gid}",
            f"--group=VASP6=vasp6:{vasp6_gid}",
            "--below=VASP6=6.6.1",
            *extra,
        ]
        if not any(arg.startswith("--status=") for arg in extra):
            args.append("--status=success")
        return run_clear(args, {"EASYBUILD_INSTALLPATH_SOFTWARE": str(self.software)})

    def other(self, rel: str) -> str:
        return other_bits(self.software / rel)


def test_a_group_line_restricts_the_directory_its_recipe_declares(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(
        [
            "NBO/7.0.10-GCC-14.2.0",
            "GROMACS/2025.2-foss-2025a",
            "Python/3.13.1-GCCcore-14.2.0",
        ]
    )
    recipe = tree.recipe("NBO7-7.0.10-GCC-14.2.0.eb", NBO_RECIPE)
    out = tree.apply(
        "NBO7-7.0.10-GCC-14.2.0.eb",
        tree.gid,
        [f"--recipe={recipe}"],
    )
    assert out.returncode == 0, combined(out)
    assert other_bits(tree.software) == "r-x"
    assert tree.other("GROMACS") == "r-x"
    assert tree.other("Python") == "r-x"
    assert tree.other("NBO") == "---"
    assert tree.other("NBO/7.0.10-GCC-14.2.0") == "---"
    assert (tree.software / "NBO/7.0.10-GCC-14.2.0").stat().st_gid == tree.gid


def test_an_exempt_line_is_left_open_beside_a_restricted_one(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.5.1-foss-2025a", "VASP6/6.6.1-foss-2025a"])
    out = tree.apply("VASP6-6.6.1-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6/6.6.1-foss-2025a") == "r-x"
    assert tree.other("VASP6/6.5.1-foss-2025a") == "r-x"
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6") == "--x"
    assert tree.other("VASP6/6.6.1-foss-2025a") == "r-x"
    assert tree.other("VASP6/6.5.1-foss-2025a") == "---"


def test_below_the_threshold_with_nothing_exempt_the_parent_closes(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.5.1-foss-2025a"])
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6") == "---"


def test_a_group_that_cannot_be_set_fails_the_line(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.5.1-foss-2025a"])
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", foreign_gid(), [])
    text = combined(out)
    assert out.returncode == 1, text
    assert "licence: FAILED: chgrp to vasp6 failed on 6.5.1-foss-2025a" in text
    assert tree.other("VASP6/6.5.1-foss-2025a") == "---"


def test_a_patch_level_at_the_threshold_is_exempt_and_unlicensed_software_untouched(
    tmp_path: Path,
) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.6.1.pl2-foss-2025a", "GROMACS/2025.2-foss-2025a"])
    out = tree.apply("VASP6-6.6.1.pl2-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6/6.6.1.pl2-foss-2025a") == "r-x"
    out = tree.apply("GROMACS-2025.2-foss-2025a.eb", tree.gid, [])
    text = combined(out)
    assert out.returncode == 0, text
    assert "GROMACS is not licensed software" in text
    assert tree.other("GROMACS") == "r-x"
    assert tree.other("GROMACS/2025.2-foss-2025a") == "r-x"


def test_a_group_line_without_a_software_root_changes_nothing(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.5.1-foss-2025a"])
    out = run_clear(
        [
            "exec",
            "licence-apply",
            "--easyconfig=VASP6-6.5.1-foss-2025a.eb",
            "--status=success",
            "--stem=VASP6-6.5.1-foss-2025a",
            "--licensed=VASP6",
            f"--log-dir={tree.log_dir}",
            f"--group=VASP6=vasp6:{tree.gid}",
        ],
        {},
    )
    text = combined(out)
    assert out.returncode == 1, text
    assert "cannot tell which directory to restrict" in text
    assert "licence: FAILED: licensed, could not tell which directory" in text
    assert tree.other("VASP6/6.5.1-foss-2025a") == "r-x"


def test_a_reordered_versionsuffix_is_found_by_its_version(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(
        [
            "VASP6/6.4.3-foss-2024a-VASPsol-VTST",
            "GROMACS/2025.2-foss-2025a",
        ]
    )
    out = tree.apply("VASP6-6.4.3-VASPsol-VTST-foss-2024a.eb", tree.gid, [])
    text = combined(out)
    assert out.returncode == 0, text
    assert "licence:" not in text
    assert tree.other("VASP6/6.4.3-foss-2024a-VASPsol-VTST") == "---"
    assert tree.other("GROMACS") == "r-x"


def test_a_licensed_line_that_restricts_nothing_fails(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.6.1-foss-2025a", "GROMACS/2025.2-foss-2025a"])
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, [])
    text = combined(out)
    assert out.returncode == 1, text
    assert "nothing under VASP6 was restricted" in text
    assert tree.other("VASP6/6.6.1-foss-2025a") == "r-x"
    assert tree.other("GROMACS") == "r-x"


def test_the_wrong_build_is_loud_and_the_right_one_quiet(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path / "nbo")
    tree.tree(["NBO7/7.0-i4", "NBO/7.0.11-GCC-14.2.0"])
    out = tree.apply("NBO7-7.0.11-GCC-14.2.0.eb", tree.gid, [])
    text = combined(out)
    assert out.returncode == 1, text
    assert "version 7.0.11 not found under NBO7" in text

    tree = LicenceTree(tmp_path / "vasp")
    tree.tree(["VASP6/6.5.1-foss-2024a"])
    recipe = tree.recipe(
        "VASP6-6.5.1-foss-2025a.eb",
        "name = 'VASP6'\nversion = '6.5.1'\ntoolchain = {'name': 'foss', 'version': '2025a'}\n",
    )
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, [f"--recipe={recipe}"])
    text = combined(out)
    assert out.returncode == 1, text
    assert "6.5.1-foss-2025a not found under VASP6" in text
    tree.tree(["VASP6/6.5.1-foss-2025a"])
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, [f"--recipe={recipe}"])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6/6.5.1-foss-2025a") == "---"


def test_a_line_that_did_not_install_reports_no_licence_failure(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.5.1-foss-2025a"])
    out = tree.apply("VASP6-6.5.2-foss-2025a.eb", tree.gid, ["--status=failed"])
    text = combined(out)
    assert out.returncode == 0, text
    assert "licence:" not in text
    assert tree.other("VASP6/6.5.1-foss-2025a") == "---"


def test_a_declared_name_of_other_licensed_software_is_refused(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(
        [
            "VASP5/6.5.2-foss-2025a",
            "VASP5/5.4.4.pl2-foss-2020a",
            "VASP6/6.5.1-foss-2025a",
        ]
    )
    recipe = tree.recipe(
        "VASP6-6.5.2-foss-2025a.eb",
        "name = 'VASP5'\nversion = '6.5.2'\n",
    )
    out = tree.apply(
        "VASP6-6.5.2-foss-2025a.eb",
        foreign_gid(),
        [f"--recipe={recipe}"],
    )
    text = combined(out)
    assert out.returncode == 1, text
    assert "not this software's directory" in text
    assert tree.other("VASP5") == "r-x"
    assert tree.other("VASP5/5.4.4.pl2-foss-2020a") == "r-x"
    for bad in ("../outside", "/etc", "..", "a b"):
        probe = tree.recipe("probe.eb", f"name = '{bad}'\n")
        out = tree.apply(
            "VASP6-6.5.1-foss-2025a.eb",
            tree.gid,
            [f"--recipe={probe}"],
        )
        assert out.returncode == 1, f"{bad}: {combined(out)}"
        assert tree.other("VASP6/6.5.1-foss-2025a") == "r-x", bad


def test_build_logs_close_on_both_paths(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path / "exempt")
    tree.tree(
        [
            "VASP6/6.5.1-foss-2025a/easybuild",
            "VASP6/6.6.1-foss-2025a/easybuild",
        ]
    )
    out = tree.apply("VASP6-6.6.1-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6/6.6.1-foss-2025a/easybuild") == "---"
    assert tree.other("VASP6/6.6.1-foss-2025a") == "r-x"

    tree = LicenceTree(tmp_path / "below")
    tree.tree(
        [
            "VASP6/6.5.1-foss-2025a/easybuild",
            "VASP6/6.6.1-foss-2025a/easybuild",
        ]
    )
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert tree.other("VASP6/6.6.1-foss-2025a/easybuild") == "---"
    assert tree.other("VASP6/6.6.1-foss-2025a") == "r-x"
    assert tree.other("VASP6/6.5.1-foss-2025a") == "---"


def test_the_lines_logs_close_and_others_stay(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["VASP6/6.6.1-foss-2025a"])
    logs = tree.log_dir
    for name in (
        "VASP6-6.6.1-foss-2025a.stdout.log",
        "VASP6-6.6.1-foss-2025a.probe.log",
        "GROMACS-2025.2-foss-2025a.stdout.log",
    ):
        (logs / name).write_text("x", encoding="utf-8")
        os.chmod(logs / name, 0o644)
    keep = logs / "easybuild-logs" / "VASP6-6.6.1-foss-2025a"
    keep.mkdir(parents=True, exist_ok=True)
    (keep / "easybuild.log").write_text("x", encoding="utf-8")
    chmod_tree(logs / "easybuild-logs", 0o755)
    out = tree.apply("VASP6-6.6.1-foss-2025a.eb", tree.gid, [])
    assert out.returncode == 0, combined(out)
    assert other_bits(logs / "VASP6-6.6.1-foss-2025a.stdout.log") == "---"
    assert other_bits(logs / "VASP6-6.6.1-foss-2025a.probe.log") == "---"
    assert other_bits(keep / "easybuild.log") == "---"
    assert other_bits(logs / "GROMACS-2025.2-foss-2025a.stdout.log") == "r--"
    assert (logs / "VASP6-6.6.1-foss-2025a.stdout.log").stat().st_mode & 0o040 == 0o040


def test_an_installpath_software_line_is_restricted_in_its_own_tree(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["GROMACS/2026.4-foss-2026.1"])
    noarch = tree.dir / "noarch"
    (noarch / "NBO/7.0.10-GCC-14.2.0").mkdir(parents=True, exist_ok=True)
    chmod_tree(noarch, 0o755)
    recipe = tree.recipe("NBO7-7.0.10-GCC-14.2.0.eb", NBO_RECIPE)
    out = tree.apply(
        "NBO7-7.0.10-GCC-14.2.0.eb",
        tree.gid,
        [
            f"--recipe={recipe}",
            f"--line-option=--installpath-software={noarch}/",
            f"--line-option=--installpath-modules={noarch}/modules",
        ],
    )
    assert out.returncode == 0, combined(out)
    assert other_bits(noarch / "NBO/7.0.10-GCC-14.2.0") == "---"
    assert tree.other("GROMACS") == "r-x"


def test_licensed_software_with_nothing_restricting_it_is_refused(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree(["ANSYS/2026R1"])
    out = tree.apply("ANSYS-2026R1.eb", tree.gid, ["--licensed=ANSYS"])
    text = combined(out)
    assert out.returncode == 1, text
    assert "licence: REFUSED: licensed software with nothing restricting it" in text
    assert tree.other("ANSYS/2026R1") == "r-x"


def test_arguments_it_cannot_use_exit_78(tmp_path: Path) -> None:
    tree = LicenceTree(tmp_path)
    tree.tree([])
    out = tree.apply("VASP6-6.5.1-foss-2025a.eb", tree.gid, ["--group=VASP6=vasp6"])
    assert out.returncode == 78, combined(out)
