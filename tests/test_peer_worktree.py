"""Integration tests for the peer launcher, run by test-convention-hooks.sh."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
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
            os.environ,
            HOME=str(self.home),
            TMPDIR=str(self.base),
            GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="Test",
            GIT_AUTHOR_EMAIL="test@example.com",
            GIT_COMMITTER_NAME="Test",
            GIT_COMMITTER_EMAIL="test@example.com",
        )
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

    def launch(self, start):
        return subprocess.Popen(
            [sys.executable, "-B", LAUNCHER, "review", sys.executable, "-c", WORKER],
            cwd=start,
            env=self.env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )

    def check_pair(self, start):
        rev = self.git("rev-parse", "HEAD", cwd=start)
        with self.launch(start) as first, self.launch(start) as second:
            peers = []
            for process in (first, second):
                assert process.stdout is not None
                paths = json.loads(process.stdout.readline())
                peer, reports, scratch, output = map(Path, paths)
                self.assertEqual(peer.resolve(), peer)
                self.assertEqual(peer.parent, self.root)
                self.assertEqual(self.git("rev-parse", "HEAD", cwd=peer), rev)
                self.assertEqual(
                    self.git("branch", "--show-current", cwd=peer), peer.name
                )
                self.assertEqual(self.git("status", "--porcelain", cwd=peer), "")
                listing = self.git("worktree", "list", "--porcelain", "-z")
                self.assertEqual(listing.split("\0").count(f"worktree {peer}"), 1)
                self.assertEqual(reports, self.home / ".claude/artifacts" / peer.name)
                self.assertEqual(scratch.parent, self.base)
                for private in (scratch, reports):
                    self.assertEqual(private.stat().st_mode & 0o777, 0o700)
                self.assertEqual(output, peer.with_suffix(".output"))
                self.assertEqual((output / "build").read_text(), "result")
                self.git("check-ignore", "-q", str(output / "build"))
                peers.append((peer, reports, scratch))

            for left, right in zip(*peers):
                self.assertNotEqual(left, right)
            # Both commands are waiting for EOF while this process writes a report.
            report = peers[0][1] / "report.md"
            report.write_text("review")
            for process in (first, second):
                process.communicate(timeout=10)
                self.assertEqual(process.returncode, 0)
        self.assertEqual(report.read_text(), "review")
        for _, _, scratch in peers:
            self.assertFalse(scratch.exists())

    def test_parallel(self):
        self.check_pair(self.repo)

    def test_from_linked(self):
        start = self.root / "existing checkout"
        self.git("worktree", "add", "-q", "-b", "existing", str(start))
        self.git("commit", "--allow-empty", "-qm", "Linked change", cwd=start)
        (start / "subdir").mkdir()
        self.check_pair(start / "subdir")
        self.assertFalse((start / ".worktrees").exists())
        self.assertEqual(self.git("status", "--porcelain", cwd=start), "")

    def test_detached(self):
        self.git("switch", "-q", "--detach")
        self.check_pair(self.repo)
        self.assertEqual(self.git("branch", "--show-current"), "")

    def refused(self, *, cwd=None, name="review"):
        sentinel = self.base / "edited"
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
        self.refused(name="../escape")
        self.assertFalse(self.root.exists())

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
