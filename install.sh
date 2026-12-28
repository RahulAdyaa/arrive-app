#!/bin/bash
# Builds Arrive on this Mac and installs it. Run it again to update.
#   ./install.sh                  Into your own Applications folder
#   ./install.sh --applications   Into /Applications
#   ./install.sh --command        Also puts the arrivectl command in ~/.local/bin
#   ./install.sh --uninstall      Disconnects your agents and removes Arrive
# It never asks for a password and downloads nothing.
#
# This is only the building. Installing, going back and removing are in get.sh,
# which does the same with the finished app from GitHub.
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
repo="$PWD"
source "$repo/get.sh" || exit 1
log="$repo/.build/install.log"
details=" The log is in $log"
need=1000   # MB. The build takes about a third of it.

usage() { sed -n '2,7p' "$repo/install.sh" | cut -c3-; }

ready() {
    # A Terminal set to open with Rosetta would build for the wrong chip.
    if [[ "$(uname -m)" == x86_64 && "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]]; then
        exec arch -arm64 /bin/bash "$repo/install.sh" "$@"
    fi
    # Apple's version 26 tools don't run on anything older. Arrive itself does.
    local mac_major mac_minor old_mac= tools version sdk major sdk_major fix free
    IFS=. read -r mac_major mac_minor _ <<<"$macos"
    if (( mac_major < 15 || mac_major == 15 && ${mac_minor:-0} < 6 )); then
        old_mac="Building Arrive needs Apple's developer tools, version 26, and those need macOS 15.6 or later. This Mac has $macos.
Update macOS, then run ./install.sh again. Arrive itself also runs on macOS 14, so the finished app works here:
  $line"
    fi
    if ! xcode-select -p >/dev/null 2>&1; then
        [[ -z "$old_mac" ]] || stop "$old_mac"
        say "Arrive is built on your Mac, which needs Apple's free Command Line Tools."
        if ask "Open Apple's installer for them now?"; then
            xcode-select --install >/dev/null 2>&1
            say "When that has finished, run ./install.sh again."
        fi
        exit 1
    fi
    tools="$(swift --version 2>&1)" || stop "Swift doesn't start:
$(tail -n 3 <<<"$tools")"
    version="$(sed -n 's/.*Swift version \([0-9][0-9.]*\).*/\1/p' <<<"$tools" | head -n 1)"
    sdk="$(xcrun --show-sdk-version 2>/dev/null)"
    major="${version%%.*}" sdk_major="${sdk%%.*}"
    if (( ${major:-0} < 6 || ${sdk_major:-0} < 26 )); then
        [[ -z "$old_mac" ]] || stop "$old_mac"
        case "$(xcode-select -p)" in
            *.app/*) fix="Update Xcode in the App Store" ;;
            *) fix="Open System Settings → General → Software Update and install “Command Line Tools for Xcode”" ;;
        esac
        stop "Arrive needs Apple's developer tools, version 26 or later. This Mac has Swift ${version:-unknown} with macOS tools ${sdk:-unknown}.
$fix, then run ./install.sh again. If no such update is offered, update macOS first."
    fi
    free="$(df -m "$repo" | awk 'END { print $4 }')"
    (( ${free:-0} >= need )) || stop "Arrive needs about $need MB of free space to build. This disk has $free MB."
}

bring() {
    mkdir -p "$repo/.build" || stop "Can't write to $repo."
    if [[ -d "$repo/.build/release" ]]; then say "Building Arrive…"
    else say "Building Arrive. The first time takes a few minutes…"; fi
    SECONDS=0
    if ! Scripts/build-app release "$repo/.build/install" >"$log" 2>&1; then
        { say ""; grep -E 'error:|No space left' "$log" | head -n 5; say "…"; tail -n 5 "$log"; } >&2
        stop "The build failed, and nothing else was changed. The whole log is in $log"
    fi
    built="$repo/.build/install/Arrive.app.off"
    say "Built in $SECONDS seconds."
}

arrive "$@" </dev/null
