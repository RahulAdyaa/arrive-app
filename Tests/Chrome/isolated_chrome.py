"""Disposable macOS Chrome for Testing sessions for Arrive's browser checks."""
import json
import os
from pathlib import Path


def prepare_chrome(profile, downloads, extensions, *, headed=False):
    executable = Path(os.environ.get("ARRIVE_TEST_BROWSER", ""))
    if executable.name != "Google Chrome for Testing" or not executable.is_file():
        raise SystemExit("Set ARRIVE_TEST_BROWSER to the Google Chrome for Testing executable.")

    # Only use the mock keychain with a brand-new profile. A separate data
    # directory by itself can still trigger the macOS Safe Storage prompt.
    profile.mkdir(mode=0o700)
    default = profile / "Default"
    default.mkdir()
    downloads.mkdir()
    (default / "Preferences").write_text(json.dumps({
        "download": {"default_directory": str(downloads), "prompt_for_download": False},
        "savefile": {"default_directory": str(downloads)},
    }))
    return [
        executable, f"--user-data-dir={profile}", "--use-mock-keychain",
        "--no-first-run", "--no-default-browser-check", "--disable-sync",
        "--disable-background-networking", "--disable-component-update",
        f"--load-extension={extensions}", *([] if headed else ["--headless"]),
    ]
