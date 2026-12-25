"""Exercise the installer only against disposable source trees and synthetic homes."""

import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def snapshot(root: Path) -> dict[str, tuple[int, str | bytes | None]]:
    """Record link text, regular file content and modes without following links."""
    result = {}
    for path in root.rglob("*"):
        mode = path.lstat().st_mode
        value = None
        if stat.S_ISLNK(mode):
            value = os.readlink(path)
        elif stat.S_ISREG(mode):
            value = path.read_bytes()
        result[str(path.relative_to(root))] = (mode, value)
    return result


class InstallLifecycle(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name).resolve()
        self.home = root / "sample  home"
        self.claude = self.home / ".claude"
        self.repo = root / "sample repo"
        self.claude.mkdir(parents=True, mode=0o700)
        self.home.chmod(0o700)
        self.settings = self.claude / "settings.json"
        self.manifest = self.claude / ".claude-defaults-install.manifest"
        self.backups = self.claude / "backups"
        self.content = self.claude / "CLAUDE.md"
        self.mcp = self.home / ".mcp.json"
        for name in ("scripts", "hooks/lib", "agents", "commands", "skills"):
            (self.repo / name).mkdir(parents=True)
        for path in (
            *ROOT.glob("scripts/*.sh"),
            ROOT / "scripts/managed-hook-migrations.json",
            ROOT / "hooks/lib/private_paths.py",
            ROOT / "settings.json",
        ):
            shutil.copy2(path, self.repo / path.relative_to(ROOT))
        for name in (
            "claude-md-template.md",
            "agents/demo.md",
            "commands/demo.md",
            "hooks/demo.sh",
        ):
            (self.repo / name).write_text("synthetic\n")

    def script(self, name, *args, error=None, path=None):
        result = subprocess.run(
            ["bash", f"scripts/{name}.sh", *args],
            cwd=self.repo,
            env={"HOME": str(self.home), "PATH": path or os.environ["PATH"]},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
            timeout=30,
        )
        if error is None:
            self.assertEqual(result.returncode, 0, result.stdout)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(error, result.stdout)
        return result.stdout

    def test_populated_lifecycle(self):
        for name in ("demo", "keep"):
            skill = self.repo / "skills" / name
            skill.mkdir()
            (skill / "SKILL.md").write_text("bundled")
        kept = self.claude / "skills/keep"
        kept.mkdir(parents=True)
        (kept / "SKILL.md").write_text("legacy")
        self.settings.write_text('{"enabledPlugins":{"fixture":true}}\n')
        self.settings.chmod(0o640)
        self.content.write_text("prior content\n")
        self.content.chmod(0o600)
        original = snapshot(self.home)

        self.script("install")
        self.assertEqual(
            os.readlink(self.claude / "skills/demo"), str(self.repo / "skills/demo")
        )
        self.assertEqual((kept / "SKILL.md").read_text(), "legacy")
        self.assertFalse(kept.is_symlink())
        installed = snapshot(self.home)
        self.assertEqual(len(list(self.backups.iterdir())), 1)
        for name in ("validate", "install", "doctor", "validate"):
            self.script(name)
            self.assertEqual(snapshot(self.home), installed, name)
        self.script("uninstall", "--dry-run")
        self.assertEqual(snapshot(self.home), installed)
        self.script("uninstall")
        after = snapshot(self.home)
        for key, prior in original.items():
            self.assertEqual(after[key], prior, key)
        self.assertFalse(any(p.is_symlink() for p in self.claude.rglob("*")))

    def test_validate_whole_request_before_writing(self):
        self.content.symlink_to("../foreign")
        self.settings.write_text("{}")
        (self.repo / "scripts/statusline.sh").chmod(0o600)
        before = snapshot(self.home), snapshot(self.repo)
        requests = (
            ("unknown",),
            ("settings", "mcp", "typo"),
            ("--force", "all", "typo"),
            ("--dry-run", "commands", "--unsupported"),
            ("--help", "bad"),
            ("hooks", ""),
        )
        for args in requests:
            with self.subTest(args=args):
                self.script("install", *args, error="Unknown component")
                self.assertEqual((snapshot(self.home), snapshot(self.repo)), before)
        for args in (("-h",), ("all", "--help"), ("--dry-run", "--force", "all")):
            with self.subTest(args=args):
                output = self.script("install", *args)
                self.assertIn("DRY-RUN" if "--dry-run" in args else "Usage:", output)
                self.assertNotIn("validation", output)
                self.assertEqual((snapshot(self.home), snapshot(self.repo)), before)

    def test_incomplete_full_setup(self):
        self.mcp.write_text("invalid optional config")
        output = self.script("install", "claude-md")
        self.assertNotIn("validation", output)
        self.assertFalse(self.settings.exists())
        output = self.script("install")
        self.assertIn("PASSED", output)
        self.assertNotIn("--- mcp ---", output)
        self.assertEqual(self.mcp.read_text(), "invalid optional config")
        self.script("validate", error=".mcp.json invalid JSON")
        source = self.repo / "claude-md-template.md"
        source.unlink()
        output = self.script("install", "all", error="incomplete")
        self.assertNotIn("Done.", output)
        self.assertIn("CLAUDE.md", output)
        source.write_text("restored")
        self.assertIn("PASSED", self.script("install", "all"))

    def test_missing_full_install_tools(self):
        bin_dir = self.home / "tools"
        bin_dir.mkdir()
        for name in ("bash", "date", "dirname", "mkdir", "python3"):
            command = shutil.which(name)
            assert command
            (bin_dir / name).symlink_to(command)
        path = str(bin_dir)
        before = snapshot(self.home), snapshot(self.repo)
        output = self.script("install", "settings", path=path)
        self.assertIn("cannot install settings", output)
        for args in ((), ("all",), ("mcp", "all")):
            with self.subTest(args=args):
                output = self.script("install", *args, path=path, error="incomplete")
                self.assertIn("jq", output)
                self.assertNotIn("Done.", output)
                self.assertEqual((snapshot(self.home), snapshot(self.repo)), before)
        (bin_dir / "python3").unlink()
        jq = shutil.which("jq")
        assert jq
        (bin_dir / "jq").symlink_to(jq)
        output = self.script("install", "all", path=path, error="incomplete")
        self.assertIn("python3", output)
        self.assertFalse(self.settings.exists())

    def test_foreign_content_links(self):
        target = self.home / "original file"
        target.write_text("untouched\n")
        for link in ("../original file", str(target), "../missing"):
            with self.subTest(link=link):
                self.content.symlink_to(link)
                self.script("install")
                installed = snapshot(self.home)
                for action in ("install", "validate", "doctor"):
                    self.script(action)
                    self.assertEqual(snapshot(self.home), installed)
                self.script("uninstall")
                self.assertEqual(os.readlink(self.content), link)
                self.assertEqual(target.read_text(), "untouched\n")
                self.assertFalse((self.home / "missing").exists())
                self.content.unlink()
                shutil.rmtree(self.backups)

    def test_fresh_and_edited_files(self):
        for edited in (False, True):
            with self.subTest(edited=edited):
                self.script("install", "settings", "mcp")
                for path in (self.settings, self.mcp):
                    self.assertTrue(path.is_file())
                    if edited:
                        path.write_text("edits")
                self.script("uninstall")
                self.assertFalse(self.manifest.exists())
                for path in (self.settings, self.mcp):
                    if edited:
                        self.assertEqual(path.read_text(), "edits")
                    else:
                        self.assertFalse(path.exists())

    def test_settings_link(self):
        self.script("install")
        self.script("validate")
        target = self.claude / "canonical settings"
        self.settings.rename(target)
        self.settings.symlink_to(target)
        before = snapshot(self.home)
        self.script("install", "settings")
        self.assertIn("PASSED", self.script("install", "all"))
        self.script("validate")
        self.script("doctor")
        self.assertEqual(before, snapshot(self.home))
        original = target.read_bytes()
        target.write_bytes(original.replace(b"gate-public-review.sh", b"other.sh"))
        self.assertNotEqual(target.read_bytes(), original)
        self.script("validate", error="settings.json")
        target.write_text("{broken")
        self.script("validate", error="invalid JSON")
        self.script("install", "settings", error="Expected one JSON object")
        self.assertEqual(target.read_text(), "{broken")
        target.unlink()
        self.script("validate", error="settings.json")
        self.script("install", "settings", error="settings.json")
        self.assertFalse(target.exists())
        self.assertEqual(os.readlink(self.settings), str(target))

    def test_settings_directory(self):
        self.settings.mkdir()
        self.script("install", "settings", error="Expected a file")
        self.assertEqual(list(self.settings.iterdir()), [])

    def test_settings_sibling_files(self):
        for suffix in ("tmp", "empty"):
            sibling = self.claude / f"settings.json.{suffix}"
            sibling.write_text("unrelated")
            sibling.chmod(0o640)
        before = snapshot(self.home)
        self.script("install", "settings")
        self.script("install", "settings")
        self.script("uninstall")
        self.assertEqual(snapshot(self.home), before)

    def test_link_to_settings_sibling(self):
        self.script("install")
        target = self.claude / "settings.json.tmp"
        self.settings.rename(target)
        self.settings.symlink_to(target.name)
        self.script("validate")
        before = snapshot(self.home)
        self.script("install", "settings")
        self.script("doctor")
        self.script("validate")
        self.assertEqual(snapshot(self.home), before)

    def test_failed_merge_releases_only_scratch_files(self):
        (self.repo / "settings.json").write_text("{broken")
        for existing in (False, True):
            with self.subTest(existing=existing):
                if existing:
                    self.settings.write_text("{}")
                before = snapshot(self.home)
                self.script("install", "settings", error="merge")
                self.assertEqual(snapshot(self.home), before)

    def test_content_directory(self):
        self.content.mkdir()
        before = snapshot(self.home)
        self.script("install", "claude-md", error="Expected a file")
        self.assertEqual(snapshot(self.home), before)

    def test_completed_backups_do_not_replay(self):
        self.content.write_text("previous install")
        self.script("install", "claude-md")
        other = self.backups / "other"
        other.mkdir()
        (other / "notes").write_text("unrelated")
        before = snapshot(other)
        self.script("uninstall")
        self.assertEqual(self.content.read_text(), "previous install")
        self.content.unlink()
        self.script("install", "claude-md")
        self.script("uninstall")
        self.assertFalse(self.content.exists())
        self.assertFalse(self.content.is_symlink())
        saved = list(self.backups.rglob("CLAUDE.md"))
        self.assertEqual(len(saved), 1)
        self.assertEqual(saved[0].read_text(), "previous install")
        self.assertEqual(snapshot(other), before)

    def test_unrecognized_backup_directory(self):
        self.content.write_text("previous install")
        self.script("install", "claude-md")
        (self.backups / "pre-claude-defaults-copy").mkdir()
        before = snapshot(self.home)
        self.script("uninstall", error="Unrecognized backup directory")
        self.assertEqual(snapshot(self.home), before)

    def test_failed_backup_retirement_stops(self):
        self.content.write_text("prior")
        self.script("install", "claude-md", "mcp")
        original = next(self.backups.iterdir())
        manifest = self.manifest.read_bytes()
        fail = self.home / "mv"
        fail.write_text("#!/bin/sh\nexit 55\n")
        fail.chmod(0o700)
        result = self.script(
            "uninstall", path=f"{self.home}:{os.environ['PATH']}", error="manual"
        )
        self.assertIn("archive", result)
        self.assertEqual((original / "CLAUDE.md").read_text(), "prior")
        self.assertEqual(self.manifest.read_bytes(), manifest)
        self.assertEqual(self.content.read_text(), "prior")
        before = snapshot(self.home)
        self.script("uninstall", error="manual")
        self.assertEqual(snapshot(self.home), before)

    def test_collision_preserves_recovery_data(self):
        self.content.symlink_to("../prior")
        self.script("install", "claude-md", "mcp")
        self.content.unlink()
        self.content.write_text("later edit")
        before = snapshot(self.home)
        self.script("uninstall", error="manual")
        self.assertEqual(snapshot(self.home), before)

    def test_changed_settings_preserve_prior_backup(self):
        self.settings.write_text("{}")
        self.script("install", "settings")
        self.settings.write_text('{"extra":"later edit"}')
        before = snapshot(self.home)
        self.script("uninstall", error="manual")
        self.assertEqual(snapshot(self.home), before)

    def test_ambiguous_generation(self):
        self.content.write_text("prior")
        self.script("install", "claude-md", "mcp")
        backup = next(self.backups.iterdir())
        sibling = backup.with_name(backup.name.rsplit("-", 1)[0] + "-9999999")
        sibling.mkdir()
        (sibling / "CLAUDE.md").write_text("competing copy")
        before = snapshot(self.home)
        self.script("uninstall", error="manual")
        self.assertEqual(snapshot(self.home), before)

    def test_latest_complete_generation(self):
        self.content.write_text("most recent")
        self.script("install", "claude-md")
        older = self.backups / "pre-claude-defaults-20000101-000000-123"
        older.mkdir()
        (older / "CLAUDE.md").write_text("older")
        omitted = older / "statusline.sh"
        omitted.write_text("older script")
        before = snapshot(self.home)
        self.script("uninstall", error="Latest backup omits")
        self.assertEqual(snapshot(self.home), before)
        omitted.unlink()
        self.script("uninstall")
        self.assertEqual(self.content.read_text(), "most recent")
        copies = sorted(p.read_text() for p in self.backups.rglob("CLAUDE.md"))
        self.assertEqual(copies, ["most recent", "older"])
        self.assertFalse(list(self.backups.glob("pre-claude-defaults-*")))

    def test_unverified_creation_records(self):
        self.script("install", "claude-md", "mcp")
        digest = self.manifest.read_text().rsplit(" ", 1)[1]
        shadow = self.home / "shadow"
        shutil.copyfile(self.mcp, shadow)
        for record in (f"created {shadow} {digest}", f"created {self.mcp} ", "unknown"):
            with self.subTest(record=record):
                self.manifest.write_text(record)
                before = snapshot(self.home)
                self.script("uninstall", error="manual")
                self.assertEqual(snapshot(self.home), before)

    def test_replacement_link(self):
        self.content.write_text("prior")
        self.script("install", "claude-md")
        self.content.unlink()
        self.content.symlink_to(self.repo / "settings.json")
        before = snapshot(self.home)
        self.script("uninstall", error="manual")
        self.assertEqual(snapshot(self.home), before)

    def test_failed_copy(self):
        self.content.write_text("prior")
        self.script("install", "claude-md", "mcp")
        backup = snapshot(self.backups)
        manifest = self.manifest.read_bytes()
        fail = self.home / "cp"
        fail.write_text("#!/bin/sh\nexit 55\n")
        fail.chmod(0o700)
        result = self.script(
            "uninstall", path=f"{self.home}:{os.environ['PATH']}", error="manual"
        )
        self.assertIn("Failed to restore", result)
        self.assertEqual(snapshot(self.backups), backup)
        self.assertEqual(self.manifest.read_bytes(), manifest)
        self.assertTrue(self.mcp.is_file())


if __name__ == "__main__":
    unittest.main()
