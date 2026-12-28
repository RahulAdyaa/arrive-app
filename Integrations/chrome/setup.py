#!/usr/bin/env python3
"""Register an Arrive Chrome host for the current user on macOS."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
DEFAULT_APP = next((app for app in (Path.home() / "Applications/Arrive.app", Path("/Applications/Arrive.app")) if app.is_dir()),
                   ROOT.parents[1] / "dist/Arrive.app")
EXTENSION = "npgkbkakmekgkmcephclegfddnppdkdd"
SOURCE = "chrome.downloads"


def registration(binary_dir, media):
    manifest = json.loads((ROOT / "extension/manifest.json").read_text())
    digest = hashlib.sha256(base64.b64decode(manifest["key"], validate=True)).hexdigest()
    extension = digest[:32].translate(str.maketrans("0123456789abcdef", "abcdefghijklmnop"))
    if extension != EXTENSION:
        raise SystemExit("The unpacked extension does not match the bundled host.")
    return {
        "name": "local.arrive.media" if media else "local.arrive.downloads",
        "description": "Arrive browser music for macOS" if media else "Arrive downloads for macOS",
        "path": str(binary_dir / ("ArriveMediaHost" if media else "ArriveChromeHost")), "type": "stdio",
        "allowed_origins": [f"chrome-extension://{EXTENSION}/"],
    }


def configure(root, install, media, app):
    folder = root / "NativeMessagingHosts"
    binary_dir = app.absolute() / "Contents/MacOS"
    config = registration(binary_dir, media)
    path = folder / (config["name"] + ".json")
    cli = binary_dir / "arrivectl"
    if not cli.is_file() or (install and not os.access(config["path"], os.X_OK)):
        raise SystemExit("Build Arrive first with ./Scripts/build-app release.")
    if install:
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if folder.is_symlink() or (folder.exists() and folder.stat().st_uid != os.geteuid()):
        raise SystemExit("Expected a local, user-owned Chrome host directory.")
    if os.path.lexists(path):
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or
                info.st_nlink != 1 or info.st_size > 8192 or json.loads(path.read_text()) != config):
            raise SystemExit("A different registration already exists. Leaving it untouched.")
    if not install:
        subprocess.run([cli, "media-revoke"] if media else [cli, "revoke", SOURCE], check=True)
        path.unlink(missing_ok=True)
        print("Removed this host. The other integration is unchanged.")
        return

    # Pairing is an explicit install action. The host never creates or rotates
    # credentials on startup, so a later revocation survives a Chrome restart.
    with tempfile.NamedTemporaryFile(mode="w", dir=folder, delete=False) as stream:
        temporary = Path(stream.name)
    try:
        temporary.write_text(json.dumps(config, indent=2) + "\n")
        subprocess.run([cli, "media-pair"] if media else [cli, "pair", SOURCE], check=True)
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)
    print("In chrome://extensions choose Load unpacked and select", ROOT / "extension")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "remove", "install-media", "remove-media"))
    parser.add_argument("--app", type=Path, default=DEFAULT_APP, help="Path to the built Arrive.app")
    parser.add_argument("--chrome-data-dir", type=Path,
                        default=Path.home() / "Library/Application Support/Google/Chrome")
    args = parser.parse_args()
    configure(args.chrome_data_dir, args.action.startswith("install"), args.action.endswith("-media"), args.app)
