"""Exercise the checked-out prompt in an isolated Windows Clink session."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time

from winpty import PtyProcess


def git(cwd, *args):
    return subprocess.check_output(
        ["git", "-c", "user.name=Snapline test", "-c", "user.email=test@example.invalid",
         *map(str, args)], cwd=cwd, text=True, encoding="utf-8",
    ).strip()


def repository(folder):
    folder.mkdir()
    git(folder, "init", "-qb", "main")
    git(folder, "commit", "--allow-empty", "-qm", "base")
    return folder


class Live:
    """Capture the actual filter return values for every Clink redraw."""

    def __init__(self, base, cwd, script, extraenv):
        profile = base / "profile"
        profile.mkdir()
        self.trace = profile / "prompts"
        script += r"""
local factory, pf = clink.promptfilter
local peak, calls, slowest = 0, 0, ''
local seq, shown = 0, ''
local function timed(name, fn)
    return function(...)
        local t = os.clock()
        local result = table.pack(fn(...))
        local elapsed = os.clock() - t
        calls = calls + 1
        if elapsed > peak then peak, slowest = elapsed, name .. ' in ' .. os.getcwd() end
        return table.unpack(result, 1, result.n)
    end
end
local begin, finish, submit = clink.onbeginedit, clink.onendedit, clink.onfilterinput
clink.onbeginedit = function(fn) return begin(timed('beginedit', fn)) end
clink.onendedit = function(fn) return finish(timed('endedit', fn)) end
clink.onfilterinput = function(fn) return submit(timed('filterinput', fn)) end
clink.promptfilter = function(...)
    pf = factory(...)
    return pf
end
dofile(os.getenv('SNAP_REVIEW_LUA'))
clink.promptfilter, clink.onbeginedit, clink.onendedit, clink.onfilterinput = factory, begin, finish, submit
local left, right = timed('filter', pf.filter), timed('rightfilter', pf.rightfilter)
clink.onbeginedit(function() seq = seq + 1 end)
pf.filter = function(...)
    shown = left(...)
    return shown
end
pf.rightfilter = function(...)
    local value = right(...)
    local f = assert(io.open(os.getenv('SNAPLINE_TEST_TRACE'), 'ab'))
    f:write(seq, '\t', calls, '\t', math.floor(peak * 1e6 + 0.5), '\t', slowest, '\t', shown or '', '\t', value or '', '\n')
    f:close()
    return value
end
"""
        (profile / "review.lua").write_text(script, encoding="utf-8")
        (profile / "clink_settings").write_text("clink.autoupdate = off\nprompt.async = true\n")
        self.shell = PtyProcess.spawn(["cmd.exe", "/d", "/q"], cwd=str(cwd),
            dimensions=(30, 200), env={**os.environ, **extraenv,
                "SNAPLINE_TEST_CLINK": shutil.which("clink_x64") or "clink_x64",
                "SNAPLINE_TEST_PROFILE": str(profile), "SNAPLINE_TEST_TRACE": str(self.trace)})
        # A terminal consumes output continuously. An unread PTY can block
        # console calls and invalidate input-thread measurements.
        self.reader = threading.Thread(target=self.drain, daemon=True)
        self.reader.start()
        self.shell.write('"%SNAPLINE_TEST_CLINK%" inject --quiet --profile "%SNAPLINE_TEST_PROFILE%" '
                         '--scripts "%SNAPLINE_TEST_PROFILE%"\r')

    def drain(self):
        try:
            while self.shell.read(8192):
                pass
        except (EOFError, OSError):
            pass

    def row(self):
        if self.trace.exists():
            lines = self.trace.read_bytes().split(b"\n")
            if len(lines) >= 2:
                row = re.sub(rb"\x1b\[[0-9;:]*m", b"", lines[-2]).decode("utf-8").split("\t", 5)
                self.calls, self.peak, self.slowest = int(row[1]), int(row[2]) / 1e6, row[3]
                return int(row[0]), row[4:]
        return 0, []

    def prompt(self):
        return self.row()[1]

    def cmd(self, line, wait=True):
        before = self.row()[0]
        self.shell.write(line + "\r")
        if wait:
            until = time.monotonic() + 8
            while time.monotonic() < until:
                if self.row()[0] > before:
                    return
                time.sleep(0.01)
            raise AssertionError(("no edit session after", line, self.prompt()))

    def close(self):
        self.shell.close(force=True)
        self.reader.join(timeout=2)


def check_discovery(base, subject):
    repo = repository(base / "ordinary")
    subdir = repo / "sub"
    subdir.mkdir()
    outside = base / "outside"
    outside.mkdir()
    other = repository(base / "other")
    gate, ready = base / "gate", base / "ready"
    gate_config = r"""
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
    shell = Live(base, outside, gate_config, extraenv={
        "SNAP_REVIEW_LUA": str(subject), "SNAPLINE_TEST_OTHER": str(other),
        "SNAPLINE_TEST_GATE": str(gate), "SNAPLINE_TEST_READY": str(ready),
    })

    def expect(label, predicate, timeout=8):
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            prompt = shell.prompt()
            if prompt and predicate(*prompt):
                print("PASS ", label, flush=True)
                return
            time.sleep(0.025)
        raise AssertionError((label, shell.prompt()))

    try:
        expect("initial outside prompt", lambda left, right: "outside" in left and "git?" not in right)
        shell.cmd("ver")
        git(outside, "init", "-b", "just-created")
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
        expect("repository removed", lambda left, right: "" not in left and "git?" not in right and "…" not in right)
        (repo / "moved-metadata").rename(repo / ".git")
        expect("repository restored without Enter", lambda left, right: "main" in left and "git?" not in right)

        ignore = base / "global-ignore"
        ignore.write_text("loose\n")
        git(repo, "config", "core.excludesFile", ignore)
        (repo / "loose").touch()
        (repo / "control").touch()
        if git(repo, "status", "--short").splitlines() != ["?? control"]:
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
        git(reftable, "init", "--ref-format=reftable", "-b", "main")
        git(reftable, "commit", "--allow-empty", "-qm", "base")
        git(reftable, "switch", "-c", "(detached)")
        shell.cmd(f'cd /d "{reftable}"')
        expect("literal (detached) branch in reftable", lambda left, right: "(detached)" in left)
        git(reftable, "switch", "--detach")
        oid = git(reftable, "rev-parse", "HEAD")[:7]
        expect("actual detached reftable HEAD", lambda left, right: oid in left)

        # A committed index can contain thousands of paths absent from the disk.
        # Feed Git the index directly so this test needs no mass file creation.
        big = repository(base / "large")
        blob = subprocess.check_output(["git", "hash-object", "-w", "--stdin"], cwd=big, input=b"").strip()
        entries = b"".join(b"100644 " + blob + b"\tfile-%05d\n" % n for n in range(40000))
        subprocess.run(["git", "update-index", "--index-info"], input=entries, cwd=big, check=True)
        git(big, "commit", "-qm", "40000 tracked files")
        shell.cmd(f'cd /d "{big}"')
        expect("large repository reports all 40000 deletions", lambda left, right: "X40000" in right)
        shell.shell.setwinsize(30, 30)
        shell.cmd("ver")
        expect("narrow terminal keeps duration and drops the clock",
               lambda left, right: re.search(r"\d(?:µs|ms|s)\b", right) and not re.search(r"\d\d:\d\d:\d\d", right))
        shell.shell.setwinsize(30, 200)
        shell.cmd("ver")
        expect("widened terminal restores Git counts and clock",
               lambda left, right: "X40000" in right and re.search(r"\d\d:\d\d:\d\d", right))

        linked = base / "linked & spaced"
        git(repo, "worktree", "add", "-qb", "linked", linked)
        shell.cmd(f'cd /d "{linked}"')
        expect("linked worktree uses its own index and branch",
               lambda left, right: "linked" in left and " wt " in left and "X40000" not in right)
        (linked / "new").touch()
        git(linked, "add", "new")
        expect("linked worktree index updates while idle", lambda left, right: "+1" in right)
        git(linked, "stash", "push", "-qm", "worktree change")
        expect("shared stash updates while idle", lambda left, right: "≡1" in right and "+1" not in right)
        (linked / "idle-edit").touch()
        expect("idle edit with no index or ref write", lambda left, right: "??1" in right, timeout=45)
        shell.cmd(f'cd /d "{other}"')
        expect("independent repository clears the stash and worktree marker",
               lambda left, right: "main" in left and " wt " not in left and "≡" not in right)
        wrapper = base / "wrapper"
        wrapper.mkdir()
        (wrapper / "where.cmd").write_text("@echo created>from-wrapper.txt\n")
        shell.cmd(f'set "PATH={wrapper};%PATH%"')
        expect("clean state before running PATH wrapper",
               lambda left, right: "main" in left and "…" not in right and "??" not in right)
        shell.cmd("where")
        expect("a PATH wrapper with a read-only tool name can create files", lambda left, right: "??1" in right)
        print(f"{shell.calls} prompt callbacks, maximum {shell.peak * 1000:.2f} ms ({shell.slowest})", flush=True)
        if shell.peak > 0.050:
            raise AssertionError(f"{shell.slowest} exceeded the 50 ms foreground budget")
    finally:
        gate.unlink(missing_ok=True)
        shell.close()


def main():
    checkout = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix="snapline-live-") as scratch:
        # Isolate Git from the user's hooks, templates, ignore rules and identities.
        os.environ.update(HOME=scratch, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        check_discovery(Path(scratch), checkout / "snapline.lua")


if __name__ == "__main__":
    main()
