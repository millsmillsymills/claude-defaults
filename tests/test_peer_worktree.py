"""Integration tests for the peer launcher, run by test-convention-hooks.sh."""

from __future__ import annotations

from contextlib import closing, contextmanager, suppress
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

LAUNCHER = Path(__file__).resolve().parents[1] / "hooks/lib/peer_worktree.py"
WORKER = """
import json, os, sys
from pathlib import Path

scratch = Path(os.environ["TMPDIR"])
output = Path(os.environ["CLAUDE_OUTPUT_DIR"])
(scratch / "test").write_text("temporary")
(output / "build").write_text("result")
print(json.dumps([os.getcwd(), os.environ["CLAUDE_REPORT_DIR"], str(scratch), str(output)]),
      flush=True)
sys.stdin.read()
"""
WAIT_FOR = """
wait_for() {
  for ((i = 0; i < 500; i++)); do
    if [[ -e $TMPDIR/$1 ]]; then return; fi
    if [[ -f $TMPDIR/failed ]]; then
      echo "Peer failed while waiting for $1" >&2
      exit 1
    fi
    sleep 0.01
  done
  echo "Timed out waiting for $1" >&2
  exit 1
}
"""


def peer_exited(process):
    # Keep the launcher PID reserved until we signal its group, even on early exit.
    if sys.platform != "darwin" or hasattr(os, "waitid"):
        flags = os.WEXITED | os.WNOHANG | os.WNOWAIT
        return os.waitid(os.P_PID, process.pid, flags) is not None

    # Apple's system Python lacks waitid.
    event = select.kevent(
        process.pid,
        filter=select.KQ_FILTER_PROC,
        flags=select.KQ_EV_ADD,
        fflags=select.KQ_NOTE_EXIT,
    )
    with closing(select.kqueue()) as queue:
        return bool(queue.control([event], 1, 0))


def stop_group(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    except PermissionError:
        # macOS reports EPERM when only the unreaped group leader remains.
        if sys.platform != "darwin" or not peer_exited(process):
            raise


class PeerTest(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        self.base = Path(fixture.name).resolve()
        self.home = self.base / "home"
        self.home.mkdir(mode=0o700)
        self.parent = self.base / "parent dir"
        self.repo = self.parent / "main checkout"
        self.root = self.repo / ".worktrees"
        self.repo.mkdir(parents=True)
        self.env = dict(
            {k: v for k, v in os.environ.items() if not k.startswith("GIT_")},
            HOME=str(self.home),
            TMPDIR=str(self.base),
            LC_ALL="C",
            GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="Test",
            GIT_AUTHOR_EMAIL="test@example.com",
            GIT_COMMITTER_NAME="Test",
            GIT_COMMITTER_EMAIL="test@example.com",
        )
        self.env.pop("PEER_NUMBER", None)
        self.git("init", "-q")
        (self.repo / ".gitignore").write_text("/.worktrees/\n")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "Initial commit")
        self.before = self.snapshot()

    def git(self, *args, cwd=None):
        return subprocess.check_output(
            ["git", *args], cwd=cwd or self.repo, env=self.env, text=True
        ).rstrip("\n")

    def snapshot(self):
        return (
            sorted(self.parent.iterdir()),
            sorted(p for p in self.repo.iterdir() if p != self.root),
            self.git("rev-parse", "HEAD"),
            self.git("status", "--porcelain", "-uall"),
        )

    def tearDown(self):
        self.assertEqual(self.snapshot(), self.before)
        self.assertEqual(self.before[-1], "")

    def launch(self, start, number):
        command = [
            sys.executable,
            "-B",
            LAUNCHER,
            "review",
            sys.executable,
            "-c",
            WORKER,
        ]
        # Files let a peer finish even if its diagnostic would fill a pipe.
        with (
            (self.base / f"{number}.out").open("wb") as output,
            (self.base / f"{number}.err").open("wb") as error,
        ):
            return subprocess.Popen(
                command,
                cwd=start,
                env=dict(self.env, PEER_NUMBER=str(number)),
                stdin=subprocess.PIPE,
                stdout=output,
                stderr=error,
                start_new_session=True,
            )

    def wait_for_startup(self, processes, deadline):
        outputs = [self.base / f"{n}.out" for n in range(1, len(processes) + 1)]
        while time.monotonic() < deadline:
            if any(peer_exited(process) for process in processes):
                (self.base / "failed").touch()
                break
            lines = [output.read_bytes() for output in outputs]
            if all(line.endswith(b"\n") for line in lines):
                return [tuple(map(Path, json.loads(line))) for line in lines]
            time.sleep(0.01)
        return []

    def stop_workers(self, processes, deadline):
        timed_out = []
        for process in processes:
            assert process.stdin is not None
            process.stdin.close()
        while time.monotonic() < deadline and not all(map(peer_exited, processes)):
            time.sleep(0.01)
        for number, process in enumerate(processes, 1):
            if not peer_exited(process):
                timed_out.append(number)
            # A stuck Git shim or worker can outlive the launcher.
            stop_group(process)

        # Signal every group before sharing one second to collect exits.
        reap_by = time.monotonic() + 1
        for process in processes:
            with suppress(subprocess.TimeoutExpired):
                process.wait(timeout=max(0, reap_by - time.monotonic()))
        return timed_out

    @contextmanager
    def workers(self, start, count=1, *, timeout=10):
        deadline = time.monotonic() + timeout
        processes = []
        try:
            for number in range(1, count + 1):
                processes.append(self.launch(start, number))
            peers = self.wait_for_startup(processes, deadline)
            if peers:
                yield peers
        finally:
            timed_out = self.stop_workers(processes, deadline)

        outcomes = []
        if timed_out:
            outcomes.append(f"Timed out after {timeout}s waiting for peers {timed_out}")
        for n, process in enumerate(processes, 1):
            error = (self.base / f"{n}.err").read_text(errors="replace")
            started = (self.base / f"{n}.out").read_bytes().endswith(b"\n")
            when = "after startup" if started else "before startup"
            code = process.returncode
            status = "not reaped" if code is None else f"exited {code}"
            outcomes.append(f"Peer {n} {status} {when}. {error}")
        diagnostic = "\n".join(outcomes)
        if timed_out or not peers or any(p.returncode != 0 for p in processes):
            self.fail(diagnostic)
        self.assertNotIn("fatal:", diagnostic)

    def registered(self):
        listing = self.git("worktree", "list", "--porcelain", "-z")
        return [
            Path(row.split("\0")[0].removeprefix("worktree "))
            for row in listing.split("\0\0")
            if row
        ]

    def check_pair(self, start):
        rev = self.git("rev-parse", "HEAD", cwd=start)
        existing = self.registered()
        # Listing while either peer is registering can hit an empty commondir.
        with self.workers(start, 2) as peers:
            listing = self.git("worktree", "list", "--porcelain", "-z").split("\0")
            # Both running sessions requested the label "review" and must each be listed once.
            self.assertEqual(
                sorted(self.registered()), sorted(existing + [p[0] for p in peers])
            )
            self.assertEqual(self.snapshot(), self.before)
            admin = {
                Path(self.git("rev-parse", "--absolute-git-dir", cwd=p[0]))
                for p in peers
            }
            self.assertEqual(len(admin), 2)
            self.assertEqual({a.parent for a in admin}, {self.repo / ".git/worktrees"})
            for peer, reports, scratch, output in peers:
                self.assertEqual(peer.resolve(), peer)
                self.assertEqual(peer.parent, self.root)
                self.assertIsNotNone(re.fullmatch(r"review-[0-9a-f]{12}", peer.name))
                self.git("check-ignore", "-q", str(peer))
                self.assertEqual(self.git("rev-parse", "HEAD", cwd=peer), rev)
                self.assertEqual(
                    self.git("branch", "--show-current", cwd=peer), peer.name
                )
                self.assertEqual(self.git("status", "--porcelain", cwd=peer), "")
                self.assertEqual(listing.count(f"worktree {peer}"), 1)
                self.assertEqual(reports, self.home / ".claude/artifacts" / peer.name)
                self.assertEqual(scratch.parent, Path(self.env["TMPDIR"]))
                for private in (scratch, reports):
                    self.assertEqual(private.stat().st_mode & 0o777, 0o700)
                self.assertEqual(output, peer.with_suffix(".output"))
                self.assertEqual((output / "build").read_text(), "result")
                self.git("check-ignore", "-q", str(output / "build"))

            for left, right in zip(*peers):
                self.assertNotEqual(left, right)
            # Both commands are waiting for EOF while this process writes a report.
            report = peers[0][1] / "report.md"
            report.write_text("review")
        self.assertEqual(report.read_text(), "review")
        for _, _, scratch, _ in peers:
            self.assertFalse(scratch.exists())

    def test_parallel(self):
        self.check_pair(self.repo)

    def check_startup_failure(self, failing):
        self.env["FAILING"] = str(failing)
        self.intercept_git(
            WAIT_FOR
            + """
if [[ " $* " == *" worktree add "* ]]; then
  if [[ $PEER_NUMBER == "$FAILING" ]]; then
    wait_for ready
    echo "forced add failure" >&2
    exit 1
  fi
  touch "$TMPDIR/ready"
  wait_for restored
fi
"""
        )
        with self.assertRaises(AssertionError) as failure:
            self.check_pair(self.repo)
        message = str(failure.exception)
        self.assertIn(
            f"Peer {failing} exited 1 before startup. forced add failure", message
        )
        self.assertIn(
            f"Peer {3 - failing} exited 1 before startup. Peer failed while waiting for restored",
            message,
        )

    def test_first_peer_fails(self):
        self.check_startup_failure(1)

    def test_second_peer_fails(self):
        self.check_startup_failure(2)

    def test_cleanup_stops_failed_peers_child(self):
        fifo = self.base / "child"
        os.mkfifo(fifo)
        self.intercept_git("""
if [[ ${PEER_NUMBER:-} == 2 ]]; then
  exec 3>"$TMPDIR/child"
  sleep 30 >&3 &
  echo "abandoned child" >&2
  exit 1
fi
""")
        with os.fdopen(os.open(fifo, os.O_RDONLY | os.O_NONBLOCK), "rb") as reader:
            with self.assertRaises(AssertionError) as failure:
                self.check_pair(self.repo)
            # EOF proves the child stopped even if its new parent has yet to reap it.
            self.assertTrue(
                select.select([reader], [], [], 1)[0], "Git child still running"
            )
            self.assertEqual(reader.read(), b"")
        message = str(failure.exception)
        self.assertIn("Peer 1 exited 0 after startup", message)
        self.assertIn("Peer 2 exited 1 before startup. abandoned child", message)

    def test_stalled_peers(self):
        self.intercept_git("""
if [[ -n ${PEER_NUMBER:-} ]]; then
  exec sleep 30
fi
""")
        with self.assertRaises(AssertionError) as failure:
            with self.workers(self.repo, 2, timeout=1):
                self.fail("Unexpected startup")
        message = str(failure.exception)
        self.assertIn("Timed out after 1s waiting for peers [1, 2]", message)
        for number in (1, 2):
            self.assertIn(
                f"Peer {number} exited {-signal.SIGKILL} before startup", message
            )

    def linked_checkout(self):
        start = self.root / "existing checkout"
        self.git("worktree", "add", "-q", "-b", "existing", str(start))
        self.git("commit", "--allow-empty", "-qm", "Linked change", cwd=start)
        return start

    def check_linked_pair(self, start):
        revision = self.git("rev-parse", "HEAD", cwd=start)
        (start / "subdir").mkdir()
        self.check_pair(start / "subdir")
        self.assertEqual(self.git("rev-parse", "HEAD", cwd=start), revision)
        self.assertEqual(self.git("branch", "--show-current", cwd=start), "existing")
        self.assertFalse((start / ".worktrees").exists())
        self.assertEqual(self.git("status", "--porcelain", cwd=start), "")

    def test_from_linked(self):
        self.check_linked_pair(self.linked_checkout())

    def test_detached(self):
        self.git("switch", "-q", "--detach")
        self.check_pair(self.repo)
        self.assertEqual(self.git("branch", "--show-current"), "")

    def test_from_primary_subdirectory(self):
        nested = self.repo / "nested dir"
        nested.mkdir()
        (nested / "notes.txt").write_text("tracked")
        self.git("add", "nested dir")
        self.git("commit", "-qm", "Add nested directory")
        self.before = self.snapshot()
        self.check_pair(nested)

    def test_from_symlinked_alias(self):
        alias = self.base / "alias checkout"
        alias.symlink_to(self.repo)
        self.env["PWD"] = str(alias)
        self.check_pair(alias)

    def test_from_detached_checkout_outside_primary(self):
        start = self.base / "outside checkout"
        self.git("worktree", "add", "-q", "--detach", str(start))
        self.git("commit", "--allow-empty", "-qm", "Outside change", cwd=start)
        revision = self.git("rev-parse", "HEAD", cwd=start)
        self.assertNotEqual(revision, self.before[2])
        self.check_pair(start)
        self.assertEqual(self.git("rev-parse", "HEAD", cwd=start), revision)
        self.assertEqual(self.git("branch", "--show-current", cwd=start), "")
        self.assertFalse((start / ".worktrees").exists())

    def test_spaces_in_private_paths(self):
        self.home = self.base / "home dir"
        self.home.mkdir(mode=0o700)
        scratch = self.base / "scratch dir"
        scratch.mkdir(mode=0o700)
        self.env.update(HOME=str(self.home), TMPDIR=str(scratch))
        self.check_pair(self.repo)

    def refused(self, *, cwd=None, name="review"):
        sentinel = self.base / "edited"
        sentinel.unlink(missing_ok=True)
        result = subprocess.run(
            [sys.executable, "-B", LAUNCHER, name, "touch", sentinel],
            cwd=cwd or self.repo,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("peer worktree", result.stderr)
        self.assertFalse(sentinel.exists())
        return result.stderr

    def test_requires_ignore(self):
        (self.repo / ".gitignore").write_text("")
        self.git("commit", "-qam", "Remove ignore rule")
        self.before = self.snapshot()
        self.refused()
        self.assertFalse(self.root.exists())

    def test_missing_primary(self):
        bare = self.base / "bare"
        self.git("clone", "-q", "--bare", str(self.repo), str(bare))
        start = self.base / "linked"
        self.git("worktree", "add", "-q", "--detach", str(start), cwd=bare)
        self.refused(cwd=start)
        self.assertFalse((bare / ".worktrees").exists())
        self.assertFalse((start / ".worktrees").exists())

    def test_bad_name(self):
        names = [
            "../escape",
            "",
            ".",
            "..",
            ".hidden",
            "-option",
            "two words",
            "a/b",
            "tab\there",
            "line\n",
            "$HOME",
            "x" * 65,
        ]
        for name in names:
            with self.subTest(name=name):
                self.refused(name=name)
                self.assertFalse(self.root.exists())
                self.assertEqual(list(self.home.iterdir()), [])
        longest = "x" * 64
        subprocess.run(
            [sys.executable, "-B", LAUNCHER, longest, sys.executable, "-c", ""],
            cwd=self.repo,
            env=self.env,
            check=True,
            timeout=10,
        )
        (peer,) = (p for p in self.root.iterdir() if not p.name.endswith(".output"))
        self.assertIsNotNone(re.fullmatch(longest + r"-[0-9a-f]{12}", peer.name))
        self.assertIn(peer, self.registered())

    def test_repository_environment(self):
        for key, value in (
            ("GIT_DIR", self.repo / ".git"),
            ("GIT_WORK_TREE", self.repo),
            ("GIT_COMMON_DIR", self.repo / ".git"),
        ):
            with self.subTest(key=key):
                self.env[key] = str(value)
                try:
                    self.assertIn("unset repository-specific", self.refused())
                finally:
                    del self.env[key]
                self.assertFalse(self.root.exists())

    def test_separate_git_dir(self):
        start = self.base / "separate checkout"
        store = self.base / "store.git"
        self.git("init", "-q", "--separate-git-dir", str(store), str(start))
        (start / ".gitignore").write_text("/.worktrees/\n")
        self.git("add", ".gitignore", cwd=start)
        self.git("commit", "-qm", "Initial commit", cwd=start)
        # Git lists the store as the primary, so the launcher stops on the missing
        # store.git/.git rather than with "cannot identify the primary checkout" (#232).
        error = self.refused(cwd=start)
        self.assertIn(f"No such file or directory: '{store / '.git'}'", error)
        self.assertFalse((start / ".worktrees").exists())
        self.assertFalse((store / ".worktrees").exists())
        self.assertEqual(self.git("status", "--porcelain", cwd=start), "")

    def test_destinations_inside_checkout(self):
        linked = self.base / "linked"
        self.git("worktree", "add", "-q", "--detach", str(linked))
        nested = self.repo / "subdir"
        nested.mkdir()
        self.before = self.snapshot()
        paths = [self.parent, self.repo, nested, linked]
        alias = self.parent.with_name("PARENT DIR")
        if alias.exists() and alias.samefile(self.parent):
            paths.extend(
                [alias, alias / self.repo.name / nested.name, self.base / "LINKED"]
            )
        for key in ("HOME", "TMPDIR"):
            original = self.env[key]
            for path in paths:
                with self.subTest(key=key, path=path):
                    self.env[key] = str(path)
                    self.refused(cwd=linked)
                    self.assertFalse(self.root.exists())
                    self.assertEqual(self.git("status", "--porcelain", cwd=linked), "")
            self.env[key] = original

    def test_executable_launcher(self):
        self.assertTrue(LAUNCHER.stat().st_mode & 0o100)

    def test_pool_is_a_checkout(self):
        self.git("worktree", "add", "-q", "--detach", str(self.root))
        before = sorted(self.root.iterdir())
        self.refused(cwd=self.root)
        self.assertEqual(sorted(self.root.iterdir()), before)
        self.assertEqual(self.git("status", "--porcelain", cwd=self.root), "")

    def test_symlink_root(self):
        (self.repo / ".git/info/exclude").write_text("/.worktrees\n")
        self.root.symlink_to(self.home)
        self.refused()
        self.assertEqual(list(self.home.iterdir()), [])

    def test_redirected_reports(self):
        (self.home / ".claude").mkdir()
        (self.home / ".claude/artifacts").symlink_to(self.parent)
        self.refused()

    def intercept_git(self, body):
        git = shutil.which("git")
        assert git is not None
        self.env["REAL_GIT"] = git
        self.env["PATH"] = str(self.base) + os.pathsep + self.env["PATH"]
        shim = self.base / "git"
        shim.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            + body
            + '\nexec "$REAL_GIT" "$@"\n'
        )
        shim.chmod(0o700)

    def test_overlapping_registrations(self):
        start = self.linked_checkout()
        self.intercept_git(
            WAIT_FOR
            + """
if [[ " $* " == *" worktree add "* ]]; then
  if [[ $PEER_NUMBER == 1 ]]; then
    wait_for second
    "$REAL_GIT" "$@"
    "$REAL_GIT" rev-parse --absolute-git-dir > "$TMPDIR/admin"
    touch "$TMPDIR/ready"
    wait_for restored
    exit 0
  elif [[ ! -f $TMPDIR/restored ]]; then
    touch "$TMPDIR/second"
    wait_for ready
    file="$(cat "$TMPDIR/admin")/commondir"
    cp "$file" "$TMPDIR/saved"
    : > "$file"
    status=0
    "$REAL_GIT" "$@" 2>"$TMPDIR/error" || status=$?
    mv "$TMPDIR/saved" "$file"
    touch "$TMPDIR/restored"
    cat "$TMPDIR/error" >&2
    exit "$status"
  fi
fi
"""
        )
        self.check_linked_pair(start)
        self.assertIn("/commondir", (self.base / "error").read_text())

    def test_incomplete_registration_during_list(self):
        other = self.linked_checkout()
        admin = Path(self.git("rev-parse", "--absolute-git-dir", cwd=other))
        self.env["COMMON"] = str(admin / "commondir")
        self.intercept_git("""
if [[ $1 == worktree && $2 == list && ! -f $TMPDIR/error ]]; then
  cp "$COMMON" "$TMPDIR/saved"
  : > "$COMMON"
  status=0
  "$REAL_GIT" "$@" 2>"$TMPDIR/error" || status=$?
  mv "$TMPDIR/saved" "$COMMON"
  cat "$TMPDIR/error" >&2
  exit "$status"
fi
""")
        with self.workers(self.repo) as peers:
            _, _, scratch, _ = peers[0]
        self.assertIn("/commondir", (self.base / "error").read_text())
        self.assertFalse(scratch.exists())
        self.assertEqual(self.git("status", "--porcelain", cwd=other), "")

    def test_persistent_registration_error(self):
        other = self.root / "other"
        self.git("worktree", "add", "-q", "--detach", str(other))
        admin = Path(self.git("rev-parse", "--absolute-git-dir", cwd=other))
        common = admin / "commondir"
        saved = common.read_bytes()
        self.env["COMMON"] = str(common)
        self.intercept_git("""
if [[ " $* " == *" worktree add "* ]]; then
  : > "$COMMON"
  echo attempt >> "$TMPDIR/attempts"
fi
""")
        try:
            error = self.refused()
            self.assertIn(str(common), error)
            self.assertEqual(error.count(str(common)), 1)
            attempts = (self.base / "attempts").read_text().splitlines()
            self.assertGreater(len(attempts), 1)
            self.assertLessEqual(len(attempts), 10)
        finally:
            common.write_bytes(saved)
        self.assertEqual(self.git("status", "--porcelain", cwd=other), "")
        self.assertFalse(any(self.base.glob("peer-*")))

    def test_translated_registration_errors(self):
        self.intercept_git("""
if [[ " $* " == *" worktree add "* ]]; then
  if mkdir "$TMPDIR/italian" 2>/dev/null; then
    echo "fatal: lettura di .git/worktrees/-/commondir non riuscita" >&2
    exit 128
  elif mkdir "$TMPDIR/korean" 2>/dev/null; then
    echo "fatal: .git/worktrees/-/commondir을(를) 읽는데 실패했습니다" >&2
    exit 128
  fi
fi
""")
        with self.workers(self.repo) as peers:
            _, _, scratch, _ = peers[0]
        self.assertTrue((self.base / "korean").is_dir())
        self.assertFalse(scratch.exists())

    def test_unrelated_add_failure(self):
        self.intercept_git("""
if [[ " $* " == *" worktree add "* ]]; then
  echo attempt >> "$TMPDIR/attempts"
  echo "fatal: failed to read .git/worktrees/-/commondir.lock: denied" >&2
  exit 128
fi
""")
        self.assertIn("commondir.lock: denied", self.refused())
        self.assertEqual((self.base / "attempts").read_text(), "attempt\n")

    def test_existing_branch(self):
        self.intercept_git("""
if [[ $1 == check-ignore && ${!#} == .worktrees/?* && ${!#} != *.output ]]; then
  path=${!#}
  "$REAL_GIT" branch "${path##*/}"
fi
""")
        self.assertIn("already exists", self.refused())
        self.assertFalse(any(self.root.glob("*/.git")))

    def test_collision_with_empty_directory(self):
        self.intercept_git("""
if [[ " $* " == *" check-ignore "* && ${!#} == .worktrees/?* && ${!#} != *.output ]]; then
  mkdir -p "${!#}"
fi
""")
        self.refused()
        (reserved,) = self.root.iterdir()
        self.assertEqual(list(reserved.iterdir()), [])
        self.assertEqual(
            self.git("worktree", "list", "--porcelain").count("worktree "), 1
        )

    def test_output_collision(self):
        self.intercept_git("""
if [[ $1 == read-tree ]]; then
  if [[ $COLLISION == link ]]; then
    ln -s "$HOME" "$PWD.output"
  else
    mkdir "$PWD.output"
  fi
fi
""")
        for collision in ("directory", "link"):
            with self.subTest(collision=collision):
                # A fresh HOME keeps one case from failing on state the other left.
                self.home = self.base / f"home {collision}"
                self.home.mkdir(mode=0o700)
                self.env.update(HOME=str(self.home), COLLISION=collision)
                self.refused()
                self.assertEqual(list(self.home.iterdir()), [])
        outputs = sorted(self.root.glob("*.output"))
        self.assertEqual([p.is_symlink() for p in outputs].count(True), 1)
        for output in outputs:
            if not output.is_symlink():
                self.assertEqual(list(output.iterdir()), [])

    def test_duplicate_primary(self):
        self.intercept_git("""
if [[ " $* " == *" worktree list "* ]]; then
  "$REAL_GIT" "$@"
fi
""")
        self.refused()
        self.assertFalse(self.root.exists())

    def test_ignore_lost_before_launch(self):
        self.intercept_git("""
if [[ $1 == check-ignore && -d .worktrees ]]; then
  exit 1
fi
""")
        self.refused()
        self.assertTrue(any(self.root.glob("*/.gitignore")))

    def test_swapped_reservation(self):
        self.intercept_git("""
if [[ " $* " == *" worktree add "* ]]; then
  mv "$PWD" "$PWD.saved"
  ln -s "$HOME" "$PWD"
fi
""")
        self.refused()
        self.assertTrue(any(p.is_symlink() for p in self.root.iterdir()))
        self.assertFalse((self.home / ".git").exists())
        self.assertFalse(any(self.root.glob("*/.gitignore")))

    def test_branch_changed_at_registration_check(self):
        self.intercept_git("""
if [[ " $* " == *" worktree list "* && -d .worktrees ]]; then
  "$REAL_GIT" "$@"
  "$REAL_GIT" -C "$(dirname .worktrees/review-*/.git)" symbolic-ref HEAD refs/heads/other
  exit 0
fi
""")
        self.refused()
        self.assertTrue(any(self.root.glob("*/.git")))
        self.assertFalse(any(self.root.glob("*/.gitignore")))

    def test_registration_changed_after_checkout(self):
        self.intercept_git("""
if [[ $1 == read-tree ]]; then
  "$REAL_GIT" "$@"
  "$REAL_GIT" symbolic-ref HEAD refs/heads/other
  exit 0
fi
""")
        self.refused()
        self.assertTrue(any(self.root.glob("*/.gitignore")))

    def test_replaced_scratch(self):
        self.intercept_git("""
if [[ " $* " == *" worktree list "* ]]; then
  for path in "$TMPDIR"/peer-*; do
    if [[ -d $path && ! -L $path ]]; then
      mv "$path" "$HOME/saved"
      ln -s "$HOME" "$path"
    fi
  done
fi
""")
        self.refused()
        self.assertTrue((self.home / "saved").is_dir())


if __name__ == "__main__":
    unittest.main()
