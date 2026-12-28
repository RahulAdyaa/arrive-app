"""Verify test profile isolation without starting a browser or using Keychain."""
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from isolated_chrome import prepare_chrome


class IsolatedChromeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.browser = self.root / "Google Chrome for Testing"
        self.browser.touch()
        env = patch.dict(os.environ, ARRIVE_TEST_BROWSER=str(self.browser))
        env.start()
        self.addCleanup(env.stop)

    def test_headless_and_visible_use_mock_keychain_and_fresh_profiles(self):
        for headed in (False, True):
            with self.subTest(headed=headed):
                profile = self.root / f"profile-{headed}"
                cmd = prepare_chrome(profile, self.root / f"downloads-{headed}", "fixture", headed=headed)
                self.assertEqual(cmd[0], self.browser)
                self.assertIn(f"--user-data-dir={profile}", cmd)
                self.assertIn("--use-mock-keychain", cmd)
                self.assertIn("--disable-sync", cmd)
                self.assertEqual("--headless" in cmd, not headed)
                self.assertTrue((profile / "Default/Preferences").is_file())

    def test_music_check_uses_visible_chrome_by_default(self):
        import page_check
        for site in page_check.SITES:
            with self.subTest(site=site), patch.object(page_check.subprocess, "Popen") as popen, \
                    patch.object(page_check, "observe", return_value=True):
                page_check.check(site, "abcdefghijk", None)
                args = popen.call_args.args[0]
                self.assertEqual("--headless" in args, site != "youtubeMusic")
                self.assertIn("--use-mock-keychain", args)
                self.assertIn("--mute-audio", args)

    def test_rejects_existing_profile(self):
        profile = self.root / "existing"
        profile.mkdir()
        with self.assertRaises(FileExistsError):
            prepare_chrome(profile, self.root / "downloads", "fixture")
        self.assertFalse(list(profile.iterdir()))

    def test_rejects_everyday_browser(self):
        browser = self.root / "Google Chrome"
        browser.touch()
        os.environ["ARRIVE_TEST_BROWSER"] = str(browser)
        with self.assertRaises(SystemExit):
            prepare_chrome(self.root / "profile", self.root / "downloads", "fixture")


if __name__ == "__main__":
    unittest.main()
