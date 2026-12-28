"""Check local host registration only inside a disposable Chrome data root."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CHROME = ROOT / "Integrations/chrome"
APP = Path(os.environ.get("ARRIVE_BUILD_DIR", ROOT / "dist")) / "Arrive.app"
if not APP.exists():
    APP = APP.with_name("Arrive.app.off")  # A test build.
ORIGIN = "chrome-extension://npgkbkakmekgkmcephclegfddnppdkdd/"


class ChromeSetupTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="arrive-setup-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "hub"
        self.folder = self.root / "Test Browser" / "NativeMessagingHosts"
        self.file = self.folder / "local.arrive.downloads.json"

    def configure(self, action):
        return subprocess.run([sys.executable, CHROME / "setup.py", action,
                               "--chrome-data-dir", self.folder.parent, "--app", APP],
                              env=dict(os.environ, ARRIVE_HOME=str(self.home)),
                              timeout=5, capture_output=True).returncode

    def test_registration_matches_bundled_host_and_revokes_only_chrome(self):
        manifest = json.loads((CHROME / "extension/manifest.json").read_text())
        self.assertEqual(manifest["manifest_version"], 3)
        self.assertEqual(sorted(manifest["permissions"]), ["downloads", "nativeMessaging"])
        self.assertNotIn("host_permissions", manifest)
        self.assertEqual(manifest["incognito"], "not_allowed")
        self.assertEqual(self.configure("install"), 0)
        data = json.loads(self.file.read_text())
        self.assertEqual(data["name"], "local.arrive.downloads")
        self.assertEqual(data["allowed_origins"], [ORIGIN])
        self.assertEqual(data["type"], "stdio")
        self.assertEqual(Path(data["path"]), APP / "Contents/MacOS/ArriveChromeHost")
        self.assertEqual(stat.S_IMODE(self.file.stat().st_mode), 0o600)
        credential = self.home / "chrome.downloads.token"
        self.assertEqual(credential.stat().st_size, 64)
        self.assertEqual(self.configure("install"), 0)
        self.assertEqual(self.configure("remove"), 0)
        self.assertFalse(self.file.exists())
        self.assertEqual(credential.stat().st_size, 0)
        self.assertEqual(list(self.home.iterdir()), [credential])

    def test_independent_media_install_and_removal(self):
        media = self.folder / "local.arrive.media.json"
        key = self.home / "media-v1.key"
        downloads = self.home / "chrome.downloads.token"
        self.assertEqual(self.configure("install"), 0)
        before = (self.file.stat().st_ino, downloads.stat().st_ino)
        self.assertEqual(self.configure("install-media"), 0)
        host = json.loads(media.read_text())
        self.assertEqual(host["allowed_origins"], [ORIGIN])
        self.assertEqual(host["name"], "local.arrive.media")
        self.assertEqual(Path(host["path"]), APP / "Contents/MacOS/ArriveMediaHost")
        self.assertEqual(key.stat().st_size, 64)
        self.assertEqual(stat.S_IMODE(key.stat().st_mode), 0o600)
        self.assertEqual(self.configure("remove-media"), 0)
        self.assertFalse(media.exists())
        self.assertEqual(key.stat().st_size, 0)
        self.assertEqual(before, (self.file.stat().st_ino, downloads.stat().st_ino))
        self.assertEqual(self.configure("install-media"), 0)
        self.assertEqual(self.configure("remove"), 0)
        self.assertTrue(media.exists())
        self.assertEqual(key.stat().st_size, 64)

    def test_foreign_registration_and_links_are_untouched(self):
        self.folder.mkdir(parents=True)
        target = self.root / "unrelated"
        target.write_text("{}")
        self.file.symlink_to(target)
        for action in ("install", "remove"):
            self.assertNotEqual(self.configure(action), 0)
            self.assertTrue(self.file.is_symlink())
        self.file.unlink()
        self.file.write_text("{}")
        self.assertNotEqual(self.configure("install"), 0)
        self.assertNotEqual(self.configure("remove"), 0)
        self.assertEqual(self.file.read_text(), "{}")
        self.assertEqual(target.read_text(), "{}")
        self.assertFalse(self.home.exists())


if __name__ == "__main__":
    unittest.main()
