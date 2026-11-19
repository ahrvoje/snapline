"""Replay the real Git/Clink regressions against the current checkout on Windows."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from zipfile import ZipFile


def check_discovery(driver, subject):
    import time

    base = driver.root("discovery")
    repo = driver.repo(base / "ordinary")
    subdir = repo / "sub"
    subdir.mkdir()
    outside = base / "outside"
    outside.mkdir()
    other = driver.repo(base / "other")
    gate, ready = base / "gate", base / "ready"
    gate_config = """
local popen = io.popenyield
io.popenyield = function(cmd, ...)
    local gate = os.getenv('SNAPLINE_TEST_GATE')
    if cmd:find('rev-parse --path-format', 1, true) and
        os.getcwd() == os.getenv('SNAPLINE_TEST_OTHER') and os.isfile(gate) then
        assert(io.open(os.getenv('SNAPLINE_TEST_READY'), 'wb')):close()
        while os.isfile(gate) do coroutine.yield() end
    end
    return popen(cmd, ...)
end
"""
    shell = driver.Live(outside, cfg=gate_config, extraenv={
        "SNAP_REVIEW_LUA": str(subject), "SNAPLINE_TEST_OTHER": str(other),
        "SNAPLINE_TEST_GATE": str(gate), "SNAPLINE_TEST_READY": str(ready),
    })

    def expect(label, predicate):
        until = time.monotonic() + 8
        while time.monotonic() < until:
            prompt = shell.prompt()
            if prompt and predicate(*prompt):
                print("PASS ", label, flush=True)
                return
            time.sleep(0.025)
        raise AssertionError((label, shell.prompt()))

    try:
        shell.cmd("ver")
        driver.git(outside, "init", "-b", "just-created")
        expect("repository created while idle", lambda left, right: "just-created" in left)

        shell.cmd(f'cd /d "{subdir}"')
        expect("nested working directory", lambda left, right: "main" in left)
        config = repo / ".git" / "config"
        original = config.read_bytes()
        config.write_bytes(b"[broken\n")
        shell.cmd("set SNAPLINE_TEST=broken")
        expect("invalid config from a subdirectory", lambda left, right: "git?" in right)
        config.write_bytes(original)
        shell.cmd("set SNAPLINE_TEST=repaired")
        expect("config repaired", lambda left, right: "main" in left and "git?" not in right)

        shell.cmd(f'cd /d "{repo}"')
        (repo / ".git").rename(repo / "moved-metadata")
        expect("repository removed", lambda left, right: "" not in left and "git?" not in right)
        (repo / "moved-metadata").rename(repo / ".git")
        expect("repository restored without Enter", lambda left, right: "main" in left and "git?" not in right)

        ignore = base / "global-ignore"
        ignore.write_text("loose\n")
        driver.git(repo, "config", "core.excludesFile", ignore)
        (repo / "loose").touch()
        (repo / "control").touch()
        if driver.git(repo, "status", "--short").splitlines() != ["?? control"]:
            raise AssertionError("Git must see just the control file before the ignore edit")
        shell.cmd("set SNAPLINE_TEST=ignore")
        expect("configured excludes file", lambda left, right: "??1" in right)
        ignore.write_text("other\n")
        expect("external edit to excludes file", lambda left, right: "??2" in right)

        gate.touch()
        shell.cmd(f'cd /d "{other}"', 0)
        until = time.monotonic() + 5
        while not ready.exists() and time.monotonic() < until:
            time.sleep(0.01)
        if not ready.exists():
            raise AssertionError("Clink did not reach the controlled discovery window")
        shell.cmd(r"echo changed>..\ordinary\from-other", 0)
        shell.cmd(f'cd /d "{repo}"', 0)
        expect("write into A while B discovery is pending", lambda left, right: "??3" in right)
        gate.unlink()

        reftable = base / "reftable"
        reftable.mkdir()
        driver.git(reftable, "init", "--ref-format=reftable", "-b", "main")
        driver.git(reftable, "commit", "--allow-empty", "-qm", "base")
        driver.git(reftable, "switch", "-c", "(detached)")
        shell.cmd(f'cd /d "{reftable}"')
        expect("literal (detached) branch in reftable", lambda left, right: "(detached)" in left)
        driver.git(reftable, "switch", "--detach")
        oid = driver.git(reftable, "rev-parse", "HEAD")[:7]
        expect("actual detached reftable HEAD", lambda left, right: oid in left)
    finally:
        gate.unlink(missing_ok=True)
        shell.close()


def main():
    checkout = Path(__file__).resolve().parents[1]
    archive = checkout / "review" / "2026-11-19-evidence.zip"
    with tempfile.TemporaryDirectory(prefix="snapline-live-") as scratch:
        with ZipFile(archive) as bundle:
            for name in ("live.py", "junction.py", "race.py", "storage.py",
                         "regressions.py", "scripts/review.lua"):
                bundle.extract(name, scratch)
        env = {**os.environ, "SNAP_REVIEW_SUBJECT": str(checkout / "snapline.lua")}
        env["PYTHONPATH"] = scratch
        for command in ([sys.executable, "regressions.py"],
                        [sys.executable, str(Path(__file__).resolve()), "--discovery"]):
            result = subprocess.run(command, cwd=scratch, env=env)
            if result.returncode:
                retained = scratch + "-failed"
                os.rename(scratch, retained)
                print("Failure evidence saved in", retained, flush=True)
                return result.returncode
        return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--discovery"]:
        import live
        check_discovery(live, Path(os.environ["SNAP_REVIEW_SUBJECT"]))
    else:
        sys.exit(main())
