"""End-to-end tests for rsync_wrapper's public preservation contract."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


REPOSITORY = Path(__file__).resolve().parent
ENTRYPOINT = Path(os.environ.get("AI_TRASH_RSYNC_ENTRYPOINT", REPOSITORY / "rsync_wrapper.sh"))


def find_gnu_rsync() -> Path:
    """Find an executable GNU rsync, rejecting shell wrappers and openrsync."""
    candidates: list[Path] = []
    for directory in os.environ.get("PATH", "").split(os.pathsep):
        if directory:
            candidates.append(Path(directory) / "rsync")
    candidates.extend(Path(path) for path in ("/opt/homebrew/bin/rsync", "/usr/local/bin/rsync", "/usr/bin/rsync", "/bin/rsync"))
    seen: set[Path] = set()
    openrsync: list[str] = []
    failures: list[str] = []
    for candidate in candidates:
        try:
            resolved = candidate.resolve(strict=True)
            if resolved in seen or not os.access(resolved, os.X_OK):
                continue
            seen.add(resolved)
            with resolved.open("rb") as executable:
                if executable.read(2) == b"#!":
                    continue
            result = subprocess.run([str(resolved), "--version"], text=True, capture_output=True, timeout=10)
            version = result.stdout + result.stderr
            if "openrsync" in version.lower():
                openrsync.append(str(resolved))
                continue
            if result.returncode == 0 and re.search(r"rsync\s+version\s+\d", version):
                return resolved
        except (OSError, subprocess.SubprocessError) as error:
            failures.append(f"{candidate}: {type(error).__name__}: {error}")
            continue
    detail = f"; openrsync found at {', '.join(openrsync)}" if openrsync else ""
    errors = f"; unusable candidates: {'; '.join(failures)}" if failures else ""
    raise AssertionError(f"GNU rsync is required; no compiled GNU rsync found in PATH{detail}{errors}")


class RsyncContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if not ENTRYPOINT.is_file():
            raise AssertionError(f"rsync entry point does not exist: {ENTRYPOINT}")
        cls.gnu_rsync = find_gnu_rsync()

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="ai-trash-rsync-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.home = self.root / "home"
        self.config = self.root / "config"
        self.cache = self.root / "cache"
        self.entry_bin = self.root / "entry-bin"
        self.real_bin = self.root / "real-bin"
        self.user_data = self.root / "user-data"
        for directory in (self.home, self.config / "ai-trash", self.cache, self.entry_bin, self.real_bin, self.user_data):
            directory.mkdir(parents=True)
        shutil.copyfile(REPOSITORY / "config.default.sh", self.config / "ai-trash/config.sh")
        with (self.config / "ai-trash/config.sh").open("a") as config_file:
            config_file.write("\nUSE_BUILTIN_BYPASS_PATTERNS=false\nBYPASS_TRASH_PATTERNS=()\n")
        (self.entry_bin / "rsync").symlink_to(ENTRYPOINT)
        (self.real_bin / "rsync").symlink_to(self.gnu_rsync)
        self.original_path = os.environ.get("PATH", "/usr/bin:/bin")
        self.environment = {
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.config),
            "XDG_CACHE_HOME": str(self.cache),
            "XDG_DATA_HOME": str(self.user_data),
            "TERM_PROGRAM": "cursor",
            "PATH": os.pathsep.join((str(self.entry_bin), str(self.real_bin), self.original_path)),
        }

    def run_rsync(self, arguments: list[str], *, native: bool = False, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
        binary = self.gnu_rsync if native else self.entry_bin / "rsync"
        return subprocess.run([str(binary), *arguments], cwd=self.root, env=self.environment, text=True,
                              input=input_text, capture_output=True, timeout=30, check=False)

    def trash_items(self) -> list[tuple[Path, str]]:
        trash = self.home / (".Trash" if os.uname().sysname == "Darwin" else ".local/share/Trash/ai-trash")
        items: list[tuple[Path, str]] = []
        if trash.exists():
            for item in trash.iterdir():
                metadata = trash / f".{item.name}.ai-trash"
                if os.uname().sysname == "Darwin" and not item.name.startswith("."):
                    result = subprocess.run(["xattr", "-s", "-p", "com.ai-trash.original-path", str(item)],
                                            cwd=self.root, env=self.environment, text=True, capture_output=True,
                                            timeout=10, check=False)
                    if result.returncode == 0:
                        items.append((item, result.stdout.strip()))
                elif not item.name.startswith(".") and metadata.is_file():
                    values = dict(line.split("=", 1) for line in metadata.read_text().splitlines() if "=" in line)
                    items.append((item, values.get("original-path", "")))
        return items

    def restore_original(self, original: Path, *, overwrite: bool = False) -> Path:
        matches = [item for item, path in self.trash_items() if path == str(original.resolve())]
        self.assertEqual(len(matches), 1, f"expected one trash item for {original}, found {matches}")
        result = subprocess.run([str(REPOSITORY / "ai-trash"), "restore", matches[0].name], cwd=self.root,
                                env=self.environment, text=True, input="y\n" if overwrite else "",
                                capture_output=True, timeout=30, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return original

    def sync_fixture(self, tag: str) -> tuple[Path, Path]:
        source, destination = self.root / f"source-{tag}", self.root / f"destination-{tag}"
        source.mkdir()
        destination.mkdir()
        return source, destination

    def test_delete_with_separator_preserves_and_restores_overwrite_and_delete(self) -> None:
        source, destination = self.sync_fixture("separator")
        (source / "changed.bin").write_bytes(b"new contents with a different size\n")
        (destination / "changed.bin").write_bytes(b"old")
        (destination / "sub").mkdir()
        (destination / "sub/deleted.bin").write_bytes(b"deleted bytes are distinct too")
        result = self.run_rsync(["-aHAX", "--numeric-ids", "--delete", "--info=stats2", "--protect-args", "--", f"{source}/", f"{destination}/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((destination / "changed.bin").read_bytes(), b"new contents with a different size\n")
        self.assertFalse((destination / "sub/deleted.bin").exists())
        self.assertEqual(len(self.trash_items()), 2, f"trash contents: {self.trash_items()}")
        self.assertEqual(self.restore_original(destination / "sub/deleted.bin").read_bytes(), b"deleted bytes are distinct too")
        self.assertEqual(self.restore_original(destination / "changed.bin", overwrite=True).read_bytes(), b"old")

    def test_delete_without_separator_preserves_and_restores_backups(self) -> None:
        source, destination = self.sync_fixture("plain")
        (source / "file").write_bytes(b"replacement is longer")
        (destination / "file").write_bytes(b"old")
        (destination / "extra").write_bytes(b"removed")
        result = self.run_rsync(["-a", "--delete", f"{source}/", f"{destination}/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(self.trash_items()), 2, f"trash contents: {self.trash_items()}")
        self.assertEqual(self.restore_original(destination / "extra").read_bytes(), b"removed")
        self.assertEqual(self.restore_original(destination / "file", overwrite=True).read_bytes(), b"old")

    def test_separator_keeps_shell_metacharacters_literal_and_leaves_sentinels(self) -> None:
        source, destination = self.root / "src space ' ; $(touch nope)", self.root / "dest space [*]"
        source.mkdir()
        destination.mkdir()
        literal = "-file ' quote ; $(touch sentinel) [*]"
        (source / literal).write_bytes(b"new value is larger")
        (destination / literal).write_bytes(b"old")
        sentinel = self.root / "sentinel"
        result = self.run_rsync(["-a", "--delete", "--", f"{source}/", f"{destination}/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(sentinel.exists(), "shell metacharacters were evaluated")
        self.assertEqual((destination / literal).read_bytes(), b"new value is larger")
        self.assertEqual(self.restore_original(destination / literal, overwrite=True).read_bytes(), b"old")

    def test_user_backup_options_and_suffix_route_backups_to_user_directory(self) -> None:
        cases = (("--backup", "--backup-dir=", "--suffix=~"), ("-b", "--backup-dir", "--suffix=.custom"))
        for index, (backup, backup_dir_option, suffix_option) in enumerate(cases):
            with self.subTest(backup=backup, backup_dir=backup_dir_option):
                source, destination = self.sync_fixture(f"user-{index}")
                (source / "file").write_bytes(b"replacement differs in length")
                (destination / "file").write_bytes(b"old")
                user_backup = self.root / f"user-backup-{index}"
                user_backup.mkdir()
                suffix = suffix_option.split("=", 1)[1]
                options = [backup, f"{backup_dir_option}{user_backup}" if backup_dir_option.endswith("=") else backup_dir_option]
                if not backup_dir_option.endswith("="):
                    options.append(str(user_backup))
                options.append(suffix_option)
                result = self.run_rsync(["-a", "--delete", *options, "--", f"{source}/", f"{destination}/"])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((user_backup / f"file{suffix}").read_bytes(), b"old")
                self.assertEqual(self.trash_items(), [], f"user backup imported into trash: {self.trash_items()}")

    def test_no_backup_and_no_backup_dir_option_routes_overwrite_without_trash(self) -> None:
        source, destination = self.sync_fixture("no-backup")
        (source / "file").write_bytes(b"replacement bytes are longer")
        (destination / "file").write_bytes(b"old")
        result = self.run_rsync(["-a", "--delete", "--no-backup", "--", f"{source}/", f"{destination}/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((destination / "file").read_bytes(), b"replacement bytes are longer")
        self.assertEqual(self.trash_items(), [])

    def test_dry_run_with_and_without_separator_does_not_change_destination_or_trash(self) -> None:
        for separator in (True, False):
            source, destination = self.sync_fixture(f"dry-{separator}")
            (source / "changed").write_bytes(b"new value longer")
            (destination / "changed").write_bytes(b"old")
            (destination / "extra").write_bytes(b"keep")
            arguments = ["-a", "--delete", "--dry-run"] + (["--"] if separator else []) + [f"{source}/", f"{destination}/"]
            result = self.run_rsync(arguments)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((destination / "changed").read_bytes(), b"old")
            self.assertEqual((destination / "extra").read_bytes(), b"keep")
            self.assertEqual(self.trash_items(), [])

    def test_missing_source_matches_native_failure_and_does_not_delete(self) -> None:
        source = self.root / "missing-source"
        statuses = []
        for native, name in ((True, "native"), (False, "wrapper")):
            destination = self.root / f"missing-destination-{name}"
            destination.mkdir()
            (destination / "sentinel").write_bytes(b"preserve me")
            result = self.run_rsync(["-a", "--delete", "--protect-args", "--", f"{source}/", f"{destination}/"], native=native)
            statuses.append((result.returncode, result.stderr))
            self.assertEqual((destination / "sentinel").read_bytes(), b"preserve me")
            self.assertEqual(sorted(path.name for path in destination.iterdir()), ["sentinel"])
        self.assertEqual(statuses[1][0], statuses[0][0], f"native={statuses[0]} wrapper={statuses[1]}")
        self.assertEqual(statuses[1][1], statuses[0][1], f"native={statuses[0]} wrapper={statuses[1]}")
        self.assertEqual(statuses[0][0], 23, f"expected native missing-source exit 23, got {statuses[0]}")
        self.assertEqual(self.trash_items(), [])

    def test_backups_are_kept_when_the_trash_cannot_be_used(self) -> None:
        source, destination = self.sync_fixture("no-trash")
        (source / "kept").write_bytes(b"kept")
        (destination / "deleted").write_bytes(b"only copy")
        (self.home / ".Trash").write_text("not a folder")
        (self.home / ".local/share").mkdir(parents=True)
        (self.home / ".local/share/Trash").write_text("not a folder")
        result = self.run_rsync(["-a", "--delete", f"{source}/", f"{destination}/"])
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((destination / "deleted").exists())
        staging = self.cache / "ai-trash/rsync-staging"
        kept = [path for path in staging.rglob("*") if path.is_file()]
        self.assertEqual([path.read_bytes() for path in kept], [b"only copy"], result.stderr)
        self.assertIn(str(staging), result.stderr)

    def test_missing_operands_and_unknown_option_match_native_without_mutation(self) -> None:
        source, destination = self.sync_fixture("invalid")
        (source / "file").write_bytes(b"source")
        (destination / "sentinel").write_bytes(b"preserve")
        for arguments in (("-a", "--delete", "--"),
                          ("-a", "--delete", "--", f"{source}/"),
                          ("-a", "--delete", "--unknown-ai-trash-test-option", "--", f"{source}/", f"{destination}/")):
            with self.subTest(arguments=arguments):
                native = self.run_rsync(list(arguments), native=True)
                wrapper = self.run_rsync(list(arguments))
                self.assertEqual(wrapper.returncode, native.returncode, f"native={native.stderr} wrapper={wrapper.stderr}")
                self.assertEqual(wrapper.stderr, native.stderr, f"native={native.stderr} wrapper={wrapper.stderr}")
                self.assertEqual((destination / "sentinel").read_bytes(), b"preserve")
                self.assertEqual(self.trash_items(), [])

    def test_all_local_protection_with_separator_preserves_overwrite_without_delete(self) -> None:
        config = self.config / "ai-trash/config.sh"
        with config.open("a") as config_file:
            config_file.write("\nRSYNC_PROTECT_ALL_LOCAL=true\n")
        source, destination = self.sync_fixture("all-local")
        (source / "file").write_bytes(b"replacement with a different size")
        (destination / "file").write_bytes(b"old")
        result = self.run_rsync(["-a", "--", f"{source}/", f"{destination}/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((destination / "file").read_bytes(), b"replacement with a different size")
        self.assertEqual(self.restore_original(destination / "file", overwrite=True).read_bytes(), b"old")

    def test_suffix_options_before_separator_keep_imported_restore_paths(self) -> None:
        for suffix_options in (("--suffix=.user",), ("--suffix", "--")):
            with self.subTest(suffix_options=suffix_options):
                source, destination = self.sync_fixture(f"suffix-{len(suffix_options)}-{suffix_options[-1]}")
                (source / "file").write_bytes(b"new contents are longer")
                (destination / "file").write_bytes(b"old")
                result = self.run_rsync(["-a", "--delete", *suffix_options, "--", f"{source}/", f"{destination}/"])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((destination / "file").read_bytes(), b"new contents are longer")
                self.assertEqual(self.restore_original(destination / "file", overwrite=True).read_bytes(), b"old")

    def test_filter_pattern_equal_to_separator_preserves_option_value(self) -> None:
        for option in ("--exclude", "--include"):
            for native in (True, False):
                with self.subTest(option=option, native=native):
                    source, destination = self.sync_fixture(f"filter-{option}-{native}")
                    (source / "file").write_bytes(b"replacement is longer")
                    (destination / "file").write_bytes(b"old")
                    (destination / "extra").write_bytes(b"deleted")
                    result = self.run_rsync(["-a", "--delete", option, "--", "--", f"{source}/", f"{destination}/"], native=native)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual((destination / "file").read_bytes(), b"replacement is longer")
                    self.assertFalse((destination / "extra").exists())
                    if not native:
                        self.assertEqual(self.restore_original(destination / "extra").read_bytes(), b"deleted")
                        self.assertEqual(self.restore_original(destination / "file", overwrite=True).read_bytes(), b"old")

    def test_relative_dash_operands_after_separator_remain_operands(self) -> None:
        source, destination = self.root / "--", self.root / "-destination [*]"
        source.mkdir()
        destination.mkdir()
        (source / "file").write_bytes(b"replacement is longer")
        (destination / "file").write_bytes(b"old")
        result = self.run_rsync(["-a", "--delete", "--", "--/", "-destination [*]/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((destination / "file").read_bytes(), b"replacement is longer")
        self.assertEqual(self.restore_original(destination / "file", overwrite=True).read_bytes(), b"old")

    def test_option_values_do_not_count_as_backup_flags(self) -> None:
        for index, options in enumerate((("--include", "--backup"), ("-aebash",), ("-ae", "--backup"))):
            with self.subTest(options=options):
                source, destination = self.sync_fixture(f"backup-value-{index}")
                (source / "file").write_bytes(b"replacement is longer")
                (destination / "file").write_bytes(b"old")
                result = self.run_rsync(["-a", "--delete", *options, "--", f"{source}/", f"{destination}/"])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.restore_original(destination / "file", overwrite=True).read_bytes(), b"old")

    def test_user_backup_after_separator_option_value_passes_through(self) -> None:
        source, destination = self.sync_fixture("user-backup-after-value")
        (source / "file").write_bytes(b"replacement is longer")
        (destination / "file").write_bytes(b"old")
        result = self.run_rsync(["-a", "--delete", "--suffix", "--", "--backup", "--", f"{source}/", f"{destination}/"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((destination / "file--").read_bytes(), b"old")
        self.assertEqual(self.trash_items(), [])


if __name__ == "__main__":
    unittest.main()
