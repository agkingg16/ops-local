"""Synthetic ZIP checks. These fixtures never execute archive contents."""

import hashlib
import importlib.util
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile


path = Path(__file__).resolve().parents[1] / "scripts/verify-preview.py"
spec = importlib.util.spec_from_file_location("verify_preview", path)
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)


class PreviewVerifier(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="ops-preview-tests-")
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.archive = self.folder / "Ops-Local-0.4.3-arm64-local.zip"

    @staticmethod
    def entry(name, mode, body=b""):
        entry = zipfile.ZipInfo(name)
        entry.create_system = 3
        entry.external_attr = mode << 16
        return entry, body

    def make_zip(self, added=(), replaced=None, identity=verifier.IDENTIFIER, version="0.4.3"):
        metadata = {"CFBundleIdentifier": identity, "CFBundlePackageType": "APPL",
                    "CFBundleExecutable": "OpsLocal", "CFBundleShortVersionString": version}
        entries = [self.entry(name, stat.S_IFDIR | 0o700) for name in sorted(verifier.DIRECTORIES)]
        for name in sorted(verifier.FILES):
            body = plistlib.dumps(metadata) if name.endswith("Info.plist") else b"synthetic"
            entries.append(self.entry(name, stat.S_IFREG | 0o600, body))
        if replaced:
            entries = [replaced if pair[0].filename == replaced[0].filename else pair for pair in entries]
        with zipfile.ZipFile(self.archive, "w") as archive:
            with warnings.catch_warnings():
                warnings.simplefilter("ignore", UserWarning)
                for entry, data in [*entries, *added]:
                    archive.writestr(entry, data)

    def sidecar(self, digest):
        checksum = self.archive.with_suffix(".zip.sha256")
        checksum.write_text(f"{digest}  {self.archive.name}\n")
        return checksum

    def test_preview_version_matches_installer(self):
        for version in ("0.0.0", "0.10.0", "999999.999999.999999"):
            self.assertEqual(verifier.preview_version(f"Ops-Local-{version}-arm64-local.zip"), version)
        for version in ("00.1.2", "1.02.3", "1.2.03", "1000000.1.2", "1.1000000.2",
                        "1.2.1000000", "1.2", "1.2.3.4", "1.2.3-beta", "1.2.３"):
            with self.subTest(version=version), self.assertRaises(verifier.InvalidPreview):
                verifier.preview_version(f"Ops-Local-{version}-arm64-local.zip")

    def test_rejects_wrong_checksum_before_unpack(self):
        self.make_zip()
        staged = self.folder / "private.zip"
        with self.assertRaisesRegex(verifier.InvalidPreview, "does not match"):
            verifier.copy_verified(self.archive, self.sidecar("0" * 64), staged)
        self.assertFalse((self.folder / verifier.APP).exists())

    def test_rejects_extra_traversal_directory_duplicate_or_symlink_before_unpack(self):
        path = verifier.PREFIX + "MacOS/OpsLocal"
        for name in ["surprise", "../escape", "unexpected/", path]:
            with self.subTest(name=name):
                self.make_zip(added=[self.entry(name, stat.S_IFREG | 0o600, b"unexpected")])
                self.assert_rejected()
        self.make_zip(replaced=self.entry(path, stat.S_IFLNK | 0o777, b"../elsewhere"))
        self.assert_rejected()

    def test_rejects_wrong_identity_before_unpack(self):
        self.make_zip(identity="invalid.preview.bundle")
        self.assert_rejected()

    def test_unpacked_bytes_remain_nonexecutable_for_signature_verification(self):
        self.make_zip()
        checksum = self.sidecar(hashlib.sha256(self.archive.read_bytes()).hexdigest())
        staged = self.folder / "private.zip"
        verifier.copy_verified(self.archive, checksum, staged)
        app = verifier.unpack(staged, self.folder, "0.4.3")
        for relative in verifier.EXECUTABLES:
            self.assertFalse((app / "Contents" / relative).stat().st_mode & 0o111)
        self.assertTrue((app / "Contents/Info.plist").is_file())

    def test_accepts_the_bundled_setup_guide_and_rejects_a_link(self):
        self.make_zip(added=[self.entry(verifier.SETUP_GUIDE, stat.S_IFREG | 0o600, b"AI setup")])
        checksum = self.sidecar(hashlib.sha256(self.archive.read_bytes()).hexdigest())
        staged = self.folder / "private.zip"
        verifier.copy_verified(self.archive, checksum, staged)
        verifier.unpack(staged, self.folder, "0.4.3")
        self.assertEqual((self.folder / verifier.SETUP_GUIDE).read_bytes(), b"AI setup")

        self.make_zip(added=[self.entry(verifier.SETUP_GUIDE, stat.S_IFLNK | 0o777, b"../elsewhere")])
        self.assert_rejected()

    def test_mit_build_requires_license_and_setup_guide(self):
        guide = self.entry(verifier.SETUP_GUIDE, stat.S_IFREG | 0o600, b"Setup")
        license_file = self.entry(verifier.LICENSE, stat.S_IFREG | 0o600, b"MIT License")
        for added in [[guide], [license_file]]:
            self.make_zip(added=added, version="0.5.0")
            with self.assertRaises(verifier.InvalidPreview):
                verifier.unpack(self.archive, self.folder, "0.5.0")
        self.make_zip(added=[guide, license_file], version="0.5.0")
        verifier.unpack(self.archive, self.folder, "0.5.0")
        self.assertEqual((self.folder / verifier.LICENSE).read_bytes(), b"MIT License")

    def assert_rejected(self):
        digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        with tempfile.TemporaryDirectory(dir=self.folder) as folder:
            work = Path(folder)
            staged = work / "private.zip"
            verifier.copy_verified(self.archive, self.sidecar(digest), staged)
            with self.assertRaises(verifier.InvalidPreview):
                verifier.unpack(staged, work, "0.4.3")
            self.assertEqual(list(work.iterdir()), [staged])


@unittest.skipUnless(sys.platform == "darwin", "The source audit uses macOS PlistBuddy")
class DistributionAudit(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="ops-audit-")
        self.addCleanup(temp.cleanup)
        root = path.parents[1]
        self.source = Path(temp.name) / "source candidate"
        self.source.mkdir()
        for folder in ("Sources", "Sensors", "Tests", "scripts"):
            shutil.copytree(root / folder, self.source / folder, symlinks=True,
                            ignore=shutil.ignore_patterns("__pycache__", ".DS_Store"))
        for name in ("LICENSE", "Info.plist", "SECURITY.md", "CONTRIBUTING.md",
                     "README.md", "AI_SETUP.md", "CLAUDE_CODE.md", "NOTICE.md", "PRIVACY.md"):
            shutil.copy2(root / name, self.source / name)

    def audit(self, expected_error=None):
        # Use the checkout verifier, never execute the candidate's scripts.
        result = subprocess.run(["/bin/bash", str(path.with_name("audit.sh")), "--source", str(self.source)],
                                text=True, capture_output=True, timeout=30)
        if expected_error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected_error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_handoff_requires_features_and_upgrade_scripts(self):
        self.audit()
        for name in ("Sources/HomeHub.swift", "Sources/BackgroundCollection.swift", "Sources/AppActivity.swift",
                     "Sources/UsageMetadata.swift", "Sources/QuotaDashboard.swift", "Sources/WorkflowResults.swift",
                     "Sources/ProfilePicker.swift", "Sources/DashboardPreferences.swift", "Sources/AppUpdates.swift", "Sources/DuetPanelReader.swift",
                     "Sources/LayoutTransfer.swift", "Sources/HistoryTransfer.swift",
                     "scripts/install-local.sh", "scripts/finalize-release.sh", "scripts/audit.sh", "Tests/ProfileChecks.swift"):
            with self.subTest(name=name):
                target = self.source / name
                saved = target.rename(target.with_suffix(".absent"))
                self.audit(name)
                saved.rename(target)
        (self.source / "Sources/Storage.swift").write_bytes(b"")
        self.audit("Sources/Storage.swift")

    def test_handoff_rejects_altered_mit_terms_or_missing_credit(self):
        for name in ("NOTICE.md", "LICENSE"):
            with self.subTest(name=name):
                target = self.source / name
                before = target.read_text()
                target.write_text(before.replace("WITHOUT WARRANTY", "WITH WARRANTY"))
                self.audit("MIT terms")
                target.write_text(before.replace("Copyright (c)", "Omitted"))
                self.audit("MIT license attribution")
                target.write_text(before)

    def test_handoff_rejects_unusable_upgrade_or_wrong_identity(self):
        upgrade = self.source / "scripts/install-local.sh"
        upgrade.chmod(0o600)
        self.audit("not executable")
        upgrade.chmod(0o700)
        info = self.source / "Info.plist"
        original = plistlib.loads(info.read_bytes())
        for field, value in (("CFBundleShortVersionString", "01.0.0"),
                             ("CFBundleIdentifier", "invalid.fixture")):
            with self.subTest(field=field):
                info.write_bytes(plistlib.dumps({**original, field: value}))
                self.audit("identity or upgrade version")


if __name__ == "__main__":
    unittest.main()
