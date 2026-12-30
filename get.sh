#!/bin/bash
# Installs Arrive, an app that shows what your Mac is doing in the notch.
# Only for MacBooks with a notch.
# https://github.com/RahulAdyaa/arrive-app
#
#   curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive-app/main/get.sh | bash
#
# It downloads the finished app from the latest release on GitHub, checks it
# and puts it in your own Applications folder. Run it again to update. It needs
# no developer tools, and it never asks for a password.
#
# Everything is a function that the last line calls, so half a download does
# nothing. install.sh uses the same functions with an app that it builds.

repository=https://github.com/RahulAdyaa/arrive-app
line="curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive-app/main/get.sh | bash"
details=

usage() { cat <<TEXT
Installs Arrive, or updates it:
  $line
With an option, end the line with "bash -s -- --uninstall" instead of "bash":
  --applications   Into /Applications instead of your own Applications folder
  --command        Also puts the arrivectl command in ~/.local/bin
  --uninstall      Disconnects your agents and removes Arrive
TEXT
}

say() { printf '%s\n' "$*"; }
# After a click on Update nobody reads this, and the app only hears the number:
# 10 no internet, 11 GitHub, 12 disk full, 13 Arrive didn't quit, 14 the new one
# didn't start, 15 no right to change the folder, 1 anything else.
# App/Updates.swift says it in the panel.
stop() { printf '\n%s\n' "$*" >&2; exit "${why:-1}"; }
# Asks the person, not standard input: with curl | bash that is this script.
# Without somebody to answer, the answer is no.
ask() {
    local answer=
    { printf '%s [y/N] ' "$1" >/dev/tty; read -r answer </dev/tty; } 2>/dev/null || say "$1 Nobody can answer here, so: no."
    [[ "$answer" == [yY]* ]]
}

# Arrive lives in the notch, so it is only for MacBooks that have one. All of
# those have an Apple chip. Only a clear no stops: a Mac that can't say goes on.
# ARRIVE_ANY_MAC=1 is for the tests on GitHub's Macs, which have no screen.
notch() {
    [[ "${ARRIVE_ANY_MAC:-}" == 1 ]] && return
    [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]] ||
        stop "Arrive is only for MacBooks with a notch, and those have an Apple chip. This Mac has an Intel chip. Nothing was changed."
    local found
    found="$(osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSScreen.screens.js.some(s => s.auxiliaryTopLeftArea.size.width > 0) ? 'notch' : 'none'" 2>/dev/null)"
    [[ "$found" != none ]] || stop "Arrive is only for MacBooks with a notch, and this Mac shows none. Nothing was changed.
If your MacBook has a notch, open its lid and run the same line again."
}

# Free megabytes on the disk of a folder. If nobody knows, that's no reason to stop.
free() { df -m "$1" 2>/dev/null | awk 'END { print ($4 ~ /^[0-9]+$/) ? $4 : 1000000 }'; }

# What this Mac needs for getting the app. install.sh has its own.
ready() {
    local folder left
    for folder in "${TMPDIR:-/tmp}" "$HOME"; do
        left="$(free "$folder")"
        (( left >= 100 )) || why=12 stop "Arrive needs about 100 MB of free space for this. The disk has $left MB. Nothing was changed."
    done
}

# Why something couldn't be written.
full() { if (( $(free "$HOME") < 30 )); then echo 12; else echo 1; fi; }

# Browsers and Arrive use the proxy in System Settings. curl needs to be told.
proxy() {
    [[ -z "${https_proxy:-}${HTTPS_PROXY:-}${ALL_PROXY:-}${all_proxy:-}" ]] || return 0
    local found
    found="$(scutil --proxy 2>/dev/null | awk '$1 == "HTTPSEnable" { on = $3 } $1 == "HTTPSProxy" { host = $3 } $1 == "HTTPSPort" { port = $3 }
        END { if (on == 1 && host != "") print "http://" host ":" (port == "" ? 443 : port) }')"
    [[ -z "$found" ]] || export https_proxy="$found"
}

fetch() {
    local bar=-s status code
    [[ -t 2 && "$1" == *.zip ]] && bar=-#
    # No --retry: with it, curl 8.14.1 of macOS says 0 after a failed download.
    status="$(curl -fL "$bar" --proto '=https' --proto-redir '=https' --connect-timeout 20 --speed-limit 1000 --speed-time 30 \
        -o "$work/$1" -w '%{http_code}' "$repository/releases/latest/download/$1")"; code=$?
    [[ $code == 0 && "$status" == 200 ]] && return
    case "$status" in
        404) why=11 stop "There is no finished Arrive to download yet. Nothing was changed.
You can build it yourself: $repository#install" ;;
        [45]??) why=11 stop "GitHub can't send Arrive right now (error $status). Nothing was changed. Try again later." ;;
        *) [[ $code != 23 ]] || why=12 stop "The disk is full. Nothing was changed."
           why=10 stop "The download didn't work. Nothing was changed. Check your internet connection, then run the same line again." ;;
    esac
}

# Leaves the new app in $built. install.sh has its own.
bring() {
    local want have
    say "Downloading Arrive…"
    proxy
    fetch Arrive.zip.sha256
    fetch Arrive.zip
    read -r want _ <"$work/Arrive.zip.sha256"
    have="$(shasum -a 256 <"$work/Arrive.zip")"
    [[ "$want" =~ ^[0-9a-f]{64}$ && "${have%% *}" == "$want" ]] ||
        why=11 stop "The download is damaged. Nothing was changed. Run the same line again."
    mkdir "$work/app" && ditto -x -k "$work/Arrive.zip" "$work/app" || why="$(full)" stop "Couldn't unpack Arrive. Nothing was changed. Is the disk full?"
    built="$work/app/Arrive.app"
}

is_arrive() {
    [[ ! -L "$1" && "$(plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null)" == "$id" ]]
}

# "pid path" of every Arrive of this person that is open now.
running() {
    local pid path
    # -a: pgrep leaves out its own ancestors, and after a click on Update the
    # open Arrive is one of them.
    for pid in $(pgrep -a -U "$(id -u)" -x Arrive); do
        path="$(ps -p "$pid" -o comm= 2>/dev/null)"
        case "$path" in */Contents/MacOS/Arrive) printf '%s %s\n' "$pid" "${path%/Contents/MacOS/Arrive}" ;; esac
    done
}

is_open() {
    local pid path found=1
    while read -r pid path; do [[ "$path" == "$1" ]] && found=0; done < <(running)
    return $found
}

# Asks like ⌘Q does, never by force.
quit() {
    local pid="$1"
    osascript -l JavaScript -e "ObjC.import('AppKit'); const a = \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid); a.isNil() ? '' : a.terminate" >/dev/null 2>&1
    for _ in {1..50}; do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.2
    done
    return 1
}

# The Arrive that the agents call. Empty if there is none.
linked() {
    local target; target="$(readlink "$data/arrivectl" 2>/dev/null)" || return 0
    case "$target" in
        */Contents/MacOS/arrivectl) [[ -x "$target" ]] && printf '%s\n' "${target%/Contents/MacOS/arrivectl}" ;;
    esac
    return 0
}

# Every other Arrive that is open or that the agents call, one path a line.
others() {
    { running | cut -d' ' -f2-; linked; } | sort -u | while read -r path; do
        [[ -z "$path" || "$path" == "$app" ]] || printf '%s\n' "$path"
    done
}

# Arrive's own entries in Chrome name the app's place. Without a new place
# they are removed.
chrome() {
    local from="$1" to="${2:-}" folder file path
    for folder in "${hosts[@]}"; do
        for file in "$folder/local.arrive.media.json" "$folder/local.arrive.downloads.json"; do
            [[ -f "$file" && ! -L "$file" && -O "$file" ]] || continue
            path="$(plutil -extract path raw -o - "$file" 2>/dev/null)"
            [[ "$path" == "$from/Contents/MacOS/"* ]] || continue
            if [[ -z "$to" ]]; then rm -f -- "$file"; continue; fi
            (umask 077; plutil -replace path -string "$to${path#"$from"}" -o "$file.new" "$file") &&
                mv -f -- "$file.new" "$file" || rm -f -- "$file.new"
        done
    done
}

uninstall() {
    is_arrive "$app" || stop "There is no Arrive in $place, so nothing was changed."
    local pid path other
    while read -r pid path; do
        [[ "$path" == "$app" ]] || continue
        say "Quitting Arrive…"
        quit "$pid" || stop "Arrive didn't quit. Quit it from Arrive's menu, then run this again. Nothing was changed."
    done < <(running)
    other="$(others | head -n 1)"
    if [[ -n "$other" ]]; then
        say "Another Arrive is in use: $other. Your agents, its data and settings stay."
    else
        say "Disconnecting your agents…"
        "$app/Contents/MacOS/Arrive" --disconnect-agents || stop "Arrive is still installed, so that you can fix this first and try again."
        if ask "Also delete Arrive's timers, history and settings?"; then
            "$app/Contents/MacOS/Arrive" --erase-settings
            # Only a real folder of this person with Arrive's own lock file in it.
            if [[ ! -e "$data" ]]; then say "Deleted."
            elif [[ -d "$data" && ! -L "$data" && -O "$data" && -f "$data/hub.lock" ]]; then rm -rf -- "$data" && say "Deleted."
            else say "The settings are deleted. $data doesn't look like Arrive's folder, so it stays."; fi
        else
            say "Kept, in $data."
        fi
    fi
    if [[ "$(readlink "$HOME/.local/bin/arrivectl" 2>/dev/null)" == "$app/Contents/MacOS/arrivectl" ]]; then
        rm -f -- "$HOME/.local/bin/arrivectl"
    fi
    chrome "$app"
    rm -rf -- "$app" || stop "Couldn't remove $app."
    say "Arrive is removed. Backups of your agents' settings stay beside those settings."
}

# Puts everything back as it was: the old app, and what was open.
back() {
    local path
    if [[ -d "$old" ]]; then rm -rf -- "$app"; mv -- "$old" "$app"
    elif [[ $placed == 1 ]]; then rm -rf -- "$app"; fi
    for path in ${closed[@]+"${closed[@]}"}; do [[ -d "$path" ]] && open "$path"; done
}

# Never deletes the only old copy, however the script ends.
clean() {
    [[ -z "$work" ]] || rm -rf -- "$work"
    if [[ -n "$old" && -d "$old" ]]; then say "Your old Arrive is kept in $old"
    elif [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi
}

# Swaps in $built and starts it. If it doesn't start, the old one comes back.
swap() {
    local pid path try started=0
    # Copy first, so that swapping is only two renames on one disk.
    stage="$(mktemp -d "$place/.arrive.XXXXXX")" || why=15 stop "Can't write to $place. Nothing was changed."
    old="$stage/Arrive.app.old"
    ditto "$built" "$stage/Arrive.app.new" || why="$(full)" stop "Couldn't copy Arrive to $place. Nothing was changed."
    # From here to the end, also a closed Terminal window can't stop it halfway.
    trap '' INT TERM HUP
    while read -r pid path; do
        say "Quitting the open Arrive…"
        quit "$pid" || { back; why=13 stop "Arrive didn't quit. Quit it from Arrive's menu, then run this again. Nothing was replaced."; }
        closed+=("$path")
    done < <(running)
    if [[ -d "$app" ]]; then mv -- "$app" "$old" || { back; stop "Couldn't replace $app. The old one is unchanged."; }; fi
    mv -- "$stage/Arrive.app.new" "$app" || { back; stop "Couldn't install Arrive in $place."; }
    placed=1

    # One that crashed leaves this behind, and then a new one that doesn't
    # start would look as if it did.
    rm -f -- "$data/hub.sock"
    say "Starting Arrive…"
    open "$app"
    # A slow Mac gets half a minute. The others are done after two seconds.
    for try in {1..120}; do
        sleep 0.25
        # Right after the old one quit, macOS may still take it for open.
        [[ $try != 20 ]] || is_open "$app" || open "$app"
        # Open, and holding on to its data folder.
        if is_open "$app" && [[ -S "$data/hub.sock" ]]; then started=$((started + 1)); else started=0; fi
        (( started >= 8 )) && break
    done
    if (( started < 8 )); then
        if [[ -d "$old" || ${#closed[@]} -gt 0 ]]; then
            while read -r pid path; do [[ "$path" == "$app" ]] && quit "$pid"; done < <(running)
            back
            [[ -d "$old" ]] && why=14 stop "The new Arrive didn't start, and the old one couldn't go back to $place.$details"
            why=14 stop "The new Arrive didn't start, so the old one is back.$details"
        fi
        stop "Arrive is in $place but didn't start. Open it there to see what is wrong."
    fi
    rm -rf -- "$old"
}

arrive() {
    set -uo pipefail
    id=local.rahuladyaa.Arrive
    data="$HOME/Library/Application Support/Arrive"
    hosts=("$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
           "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts")
    work= stage= old= built= placed=0 closed=()
    local option path link agents macos clicked remove=0 system=0 command=0 replaced=()
    for option in "$@"; do
        case "$option" in
            --uninstall) remove=1 ;;
            --applications) system=1 ;;
            --command) command=1 ;;
            -h|--help) usage; exit 0 ;;
            *) usage >&2; exit 64 ;;
        esac
    done

    [[ "$(uname -s)" == Darwin ]] || stop "Arrive runs only on a Mac."
    [[ "$HOME" == /?* && -d "$HOME" ]] || stop "HOME doesn't name your home folder."
    [[ "$(id -u)" != 0 ]] || stop "Run this without sudo. Arrive belongs to you, not to the administrator."
    # A test profile. This script only knows the usual folder and never deletes another.
    [[ "${ARRIVE_HOME:-$data}" == "$data" ]] || stop "ARRIVE_HOME is set to another folder. Run: unset ARRIVE_HOME"
    place="$HOME/Applications"
    if is_arrive "/Applications/Arrive.app" && ! is_arrive "$HOME/Applications/Arrive.app"; then place=/Applications; fi
    [[ $system == 1 ]] && place=/Applications
    # After a click on Update, this is the script inside the app to update.
    clicked="${BASH_SOURCE[0]:-}"; clicked="${clicked%/Contents/Resources/get.sh}"
    if [[ "$clicked" == */Applications/Arrive.app ]]; then place="${clicked%/Arrive.app}"; else clicked=; fi
    app="$place/Arrive.app"
    if [[ $remove == 1 ]]; then uninstall; exit 0; fi

    macos="$(sw_vers -productVersion)"
    (( ${macos%%.*} >= 14 )) || stop "Arrive needs macOS 14 or later. This Mac has $macos."
    # Someone who has Arrive can also update it with the lid closed.
    is_arrive "$app" || notch
    ready "$@"
    [[ ! -d "$place" || -w "$place" ]] || why=15 stop "You can't write to $place. Leave out --applications."
    if [[ -e "$app" || -L "$app" ]]; then
        is_arrive "$app" || stop "$app is another app. Move it away, then run this again."
    fi

    # Another Arrive is the person's decision, before a long build or download.
    # After a click nobody can answer. The other one stays where it is, and the
    # agents call the one that was clicked.
    [[ -n "$clicked" ]] || while read -r path; do replaced+=("$path"); done < <(others)
    agents="$(linked)"; [[ "$agents" == "$app" ]] && agents=
    if [[ ${#replaced[@]} -gt 0 ]]; then
        say "Another Arrive is open or connected to your agents:"
        printf '  %s\n' "${replaced[@]}"
        ask "Use the new one instead? The old one quits and stays there, renamed to end in .off." || { say "Nothing was changed."; exit 1; }
    fi

    trap clean EXIT
    work="$(mktemp -d "${TMPDIR:-/tmp}/arrive.XXXXXX")" || stop "Can't write temporary files."
    bring
    # Checked before the old one quits: whole, really Arrive, and this Mac can run it.
    codesign --verify --deep --strict "$built" >/dev/null 2>&1 && is_arrive "$built" || stop "The new app is damaged. Nothing was changed.$details"
    "$built/Contents/MacOS/arrivectl" --help >/dev/null 2>&1 || stop "The new app doesn't run on this Mac. Nothing was changed.$details"
    mkdir -p "$place" 2>/dev/null || stop "Can't create $place."
    swap

    if [[ -n "$agents" ]]; then
        ln -s "$app/Contents/MacOS/arrivectl" "$data/.arrivectl.new" && mv -f -- "$data/.arrivectl.new" "$data/arrivectl"
    fi
    # Two apps with one name confuse macOS, so only the new one keeps it.
    for path in ${replaced[@]+"${replaced[@]}"}; do
        chrome "$path" "$app"
        [[ "$path" == *.app ]] || continue
        if [[ -e "$path.off" || -L "$path" ]] || ! mv -- "$path" "$path.off" 2>/dev/null; then
            say "The other Arrive couldn't be renamed. Don't open it again: $path"
        fi
    done
    if [[ $command == 1 ]]; then
        link="$HOME/.local/bin/arrivectl"
        mkdir -p "$HOME/.local/bin"
        if [[ -e "$link" && ! -L "$link" ]]; then say "$link already exists and stays as it is."
        elif [[ -L "$link" && "$(readlink "$link")" != */Contents/MacOS/arrivectl ]]; then say "$link leads elsewhere and stays as it is."
        else ln -sfn "$app/Contents/MacOS/arrivectl" "$link" && say "The arrivectl command is in ~/.local/bin."; fi
    fi
    say "Done. Arrive is in $place and lives in your notch."
}

# Run, not loaded by install.sh. The braces make a cut-off line an error.
{ if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then arrive "$@" </dev/null; exit; fi; }
