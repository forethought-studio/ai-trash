"""End-to-end contract tests for the public ai-trash installer."""

from __future__ import annotations

import os
import plistlib
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


REPOSITORY = Path(__file__).resolve().parent
INSTALLER = REPOSITORY / "install.sh"
UNINSTALLER = REPOSITORY / "uninstall.sh"


class InstallerContractTest(unittest.TestCase):
    def test_writable_prefix_installs_without_sudo_and_loads_rendered_agent(self) -> None:
        with self.installation_fixture() as fixture:
            result = fixture.run()

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(fixture.sudo_marker.exists(), result.stdout + result.stderr)
            self.assertTrue((fixture.install_bin / "ai-trash-cleanup").stat().st_mode & stat.S_IXUSR)
            mover = fixture.install_bin / "ai-trash-move"
            self.assertTrue(mover.stat().st_mode & stat.S_IXUSR)
            self.assertIn("ai-trash-move installed", result.stdout)
            self.assertEqual(
                (fixture.install_bin / "rm").resolve(),
                (fixture.install_bin / "rm_wrapper.sh").resolve(),
            )
            plist_path = fixture.home / "Library/LaunchAgents/com.ai-trash.cleanup.plist"
            with plist_path.open("rb") as plist_file:
                plist = plistlib.load(plist_file)
            self.assertEqual(
                plist["ProgramArguments"][1], str(fixture.install_bin / "ai-trash-cleanup")
            )
            self.assertEqual(
                plist["StandardErrorPath"],
                str(fixture.home / "Library/Logs/ai-trash/cleanup.err"),
            )
            self.assertIn("bootstrap", fixture.launchctl_log.read_text())

    def test_without_compiler_installs_and_removes_an_outdated_mover(self) -> None:
        with self.installation_fixture() as fixture:
            fixture.command("xcode-select", body="exit 2\n")
            outdated = fixture.install_bin / "ai-trash-move"
            outdated.write_text("old\n")

            result = fixture.run()

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(outdated.exists())
            self.assertIn("xcode-select --install", result.stdout)

    def test_relative_prefix_is_refused_before_sudo_or_filesystem_changes(self) -> None:
        with self.installation_fixture() as fixture:
            result = fixture.run(install_bin="relative/bin")

            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("AI_TRASH_INSTALL_BIN must be an absolute path", result.stderr)
            self.assertFalse(fixture.sudo_marker.exists())

    def test_missing_absolute_prefix_is_refused_before_sudo(self) -> None:
        with self.installation_fixture() as fixture:
            missing_prefix = fixture.root / "missing-prefix"
            result = fixture.run(install_bin=str(missing_prefix))

            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn(f"install directory does not exist: {missing_prefix}", result.stderr)
            self.assertFalse(fixture.sudo_marker.exists())

    def test_non_writable_prefix_uses_the_privileged_path(self) -> None:
        with self.installation_fixture() as fixture:
            fixture.install_bin.chmod(0o555)
            result = fixture.run()

            self.assertEqual(result.returncode, 91, result.stdout + result.stderr)
            self.assertTrue(fixture.sudo_marker.exists())

    def test_writable_prefix_atomically_replaces_a_non_writable_payload(self) -> None:
        with self.installation_fixture() as fixture:
            existing = fixture.install_bin / "ai-trash-lib.sh"
            existing.write_text("old payload\n")
            existing.chmod(0o444)

            result = fixture.run()

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(fixture.sudo_marker.exists(), result.stdout + result.stderr)
            self.assertNotEqual(existing.read_text(), "old payload\n")
            self.assertTrue(existing.stat().st_mode & stat.S_IWUSR)

    def test_writable_prefix_uninstalls_without_sudo(self) -> None:
        with self.installation_fixture() as fixture:
            installed = fixture.run()
            self.assertEqual(installed.returncode, 0, installed.stdout + installed.stderr)

            result = fixture.run_uninstall()

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(fixture.sudo_marker.exists(), result.stdout + result.stderr)
            self.assertFalse((fixture.install_bin / "ai-trash-cleanup").exists())
            self.assertFalse((fixture.install_bin / "rm").exists())
            self.assertFalse((fixture.install_bin / "ai-trash-move").exists())
            self.assertFalse(
                (fixture.home / "Library/LaunchAgents/com.ai-trash.cleanup.plist").exists()
            )

    def installation_fixture(self) -> _InstallationFixture:
        return _InstallationFixture()


class _InstallationFixture:
    def __init__(self) -> None:
        temp_root = os.environ.get("TMPDIR", "/private/tmp")
        self._temporary = tempfile.TemporaryDirectory(
            prefix="ai-trash-install-test-", dir=temp_root
        )
        self.root = Path(self._temporary.name)
        self.home = self.root / "home"
        self.install_bin = self.root / "install-bin"
        self.command_bin = self.root / "commands"
        self.sudo_marker = self.root / "sudo-called"
        self.launchctl_log = self.root / "launchctl.log"
        for directory in (self.home, self.install_bin, self.command_bin):
            directory.mkdir(parents=True)
        self.command("uname", body="printf 'Darwin\\n'\n")
        self.command(
            "sudo", body='printf called > "$SUDO_MARKER"\nexit 91\n'
        )
        self.command(
            "launchctl", body='printf "%s\\n" "$*" >> "$LAUNCHCTL_LOG"\n'
        )

    def __enter__(self) -> _InstallationFixture:
        return self

    def __exit__(self, *_: object) -> None:
        self._temporary.cleanup()

    def command(self, name: str, *, body: str) -> None:
        command = self.command_bin / name
        command.write_text(f"#!/bin/bash\nset -euo pipefail\n{body}")
        command.chmod(0o755)

    def run(self, *, install_bin: str | None = None) -> subprocess.CompletedProcess[str]:
        environment = {
            "HOME": str(self.home),
            "PATH": f"{self.command_bin}:/usr/bin:/bin",
            "AI_TRASH_INSTALL_BIN": install_bin or str(self.install_bin),
            "SUDO_MARKER": str(self.sudo_marker),
            "LAUNCHCTL_LOG": str(self.launchctl_log),
        }
        return subprocess.run(
            ["/bin/bash", str(INSTALLER)],
            cwd=REPOSITORY,
            env=environment,
            text=True,
            capture_output=True,
            timeout=120,
            check=False,
        )

    def run_uninstall(self) -> subprocess.CompletedProcess[str]:
        environment = {
            "HOME": str(self.home),
            "PATH": f"{self.command_bin}:/usr/bin:/bin",
            "AI_TRASH_INSTALL_BIN": str(self.install_bin),
            "SUDO_MARKER": str(self.sudo_marker),
            "LAUNCHCTL_LOG": str(self.launchctl_log),
        }
        return subprocess.run(
            ["/bin/bash", str(UNINSTALLER)],
            cwd=REPOSITORY,
            env=environment,
            text=True,
            capture_output=True,
            timeout=120,
            check=False,
        )


if __name__ == "__main__":
    unittest.main()
