"""Synthetic ZIP checks. These fixtures never execute archive contents."""

import hashlib
import importlib.util
from pathlib import Path
import plistlib
import stat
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


if __name__ == "__main__":
    unittest.main()
