"""Adds the Now Playing helper to a staged Arrive bundle. Needs no Git and no network.

bundle.py CONTENTS   The Contents folder of the app.
"""
from pathlib import Path
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile

PIN = "9e9dcbe4f05e322a35e818c256b3e960c3a74f28"
HERE = Path(__file__).resolve().parent
NAME = "MediaRemoteAdapter"


def run(*args):
    subprocess.run(args, check=True)


ARCHS = ["-arch", "arm64", "-arch", "x86_64"] if os.environ.get("ARRIVE_UNIVERSAL") == "1" else []


def framework(src, output):
    # This Mac's chip, or both with ARRIVE_UNIVERSAL=1. Link flags as in
    # upstream CMake. No src/test client and no adapter_test entry point in this framework.
    modules = ["env", "get", "globals", "keys", "now_playing", "send", "stream", "commands"]
    units = [src / f"src/adapter/{name}.m" for name in modules]
    units += [src / "src/private/MediaRemote.m", src / "src/utility/Debounce.m",
              src / "src/utility/helpers.m"]
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as temp:
        bundle = Path(temp) / (NAME + ".framework")
        version = bundle / "Versions/A"
        resources = version / "Resources"
        resources.mkdir(parents=True)
        (bundle / "Versions/Current").symlink_to("A")
        for name in [NAME, "Resources"]:
            (bundle / name).symlink_to("Versions/Current/" + name)
        (resources / "Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleExecutable=NAME, CFBundleIdentifier="com.vandenbe." + NAME,
            CFBundleName=NAME, CFBundlePackageType="FMWK", CFBundleVersion="0.1.0",
            CFBundleShortVersionString="0.1")))
        run("xcrun", "clang", *ARCHS, "-dynamiclib", "-O2", "-fobjc-arc", "-fvisibility=default",
            "-mmacosx-version-min=14.2", "-I", src / "include", "-I", src / "src",
            *units, "-framework", "Foundation", "-framework", "AppKit",
            "-framework", "UniformTypeIdentifiers", "-install_name",
            f"@rpath/{NAME}.framework/Versions/A/{NAME}", "-o", version / NAME)
        run("codesign", "--force", "--sign", "-", bundle)
        run("codesign", "--verify", "--strict", bundle)
        dest = output / bundle.name
        if dest.exists():
            os.rename(dest, Path(temp) / "old.framework")
        os.rename(bundle, dest)
    print("Built", NAME, PIN)


def guard(binary, *options):
    run("xcrun", "clang", *ARCHS, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
        "-mmacosx-version-min=14.0", *options, HERE / "guard.c", "-o", binary)


def bundle(contents):
    vendor = HERE.parents[1] / "ThirdParty/MediaRemoteAdapter"
    framework(vendor, contents / "Frameworks")
    resources = contents / "Resources"
    shutil.copyfile(vendor / "bin/mediaremote-adapter.pl", resources / "mediaremote-adapter.pl")
    shutil.copyfile(vendor / "LICENSE", resources / "MediaRemoteAdapter-LICENSE.txt")
    guard(contents / "MacOS/ArriveNowPlaying", "-DARRIVE_BUNDLED")


if __name__ == "__main__":
    bundle(Path(sys.argv[1]))
