<div align="center">

<img src="docs/images/readme/icon.png" width="112" alt="The Arrive icon: a white letter A with a green pill across it">

# Arrive

**Everything happening on your Mac, in the notch.**

See your AI agents, builds, downloads and music at a glance.<br>
Arrive tells you when something finishes or needs you, so you can stay in the app you're using.

![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-12161f?style=flat-square) ![Swift 6](https://img.shields.io/badge/Swift-6-12161f?style=flat-square) ![Runs locally](https://img.shields.io/badge/runs-locally-12161f?style=flat-square) ![MIT licence](https://img.shields.io/badge/licence-MIT-1fbf9c?style=flat-square)

[Features](#what-you-get) · [Install](#install) · [Guide](docs/guide.md) · [How it works](docs/how-it-works.md) · [Privacy](docs/privacy.md)

<img src="docs/images/readme/launch.avif" alt="Arrive's launch video: windows pile up while Claude waits, the notch swallows them, and then it shows AI agents, an Allow button, finished jobs, dropped files and music" width="100%">

</div>

## What you get

- **Your AI agents, live.** See what Claude, Codex and [eleven other agents](#agents) are doing, and which one needs you. A small sign beside the camera shows that one is working, and the list shows how far it is if it keeps a to-do list.
- **Allow or Deny from the notch.** Read Claude's full request and answer it without switching apps.
- **One alert for everything.** Pick a build, a download and an agent, then click **Wait for All**.
- **A place for files.** Drag a file to the notch and drag it out where you need it.
- **Everything opens its source.** Click an agent, a download, a command, a song or a call, and Arrive brings you to the app it comes from.
- **Your music.** Cover, time and buttons for Spotify, Apple Music, YouTube and more, with a wave that moves to the sound.
- **Timers, alarms and a stopwatch**, always one click away.

<img src="docs/images/readme/features.png" alt="Three views of Arrive: answering Claude with Allow or Deny, dropping a file on the notch, and controlling music" width="100%">

It looks like part of macOS: a plain camera notch at rest, and Liquid Glass when it opens.

## Install

Paste this into Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive/main/get.sh | bash
```

It is made for macOS 14 or later, on Apple silicon or Intel. It needs no developer tools and no password. A window then shows the agents it found, and one click connects all of them. If something is left that only you can do, such as trusting Arrive in Codex, the window says what to click and notices when it’s done. Click the notch, or the menu bar icon on a Mac without one.

- **Update:** paste the same line again. Your settings stay.
- **Remove:** `curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive/main/get.sh | bash -s -- --uninstall`
- **Read it first:** [get.sh](get.sh) is one short script. It downloads the app from [this project's latest release](https://github.com/RahulAdyaa/arrive/releases/latest).

Arrive isn't checked by Apple, because that needs a paid developer account. If you download the zip in a browser, [macOS blocks the first start](docs/guide.md#if-you-download-the-zip-in-a-browser).

### Build it yourself

Building from source needs macOS 15.6 or later and Apple's free Command Line Tools, version 26 or later.

```sh
git clone https://github.com/RahulAdyaa/arrive.git
cd arrive
./install.sh
```

To update, run `git pull` and `./install.sh` again. To remove Arrive, run `./install.sh --uninstall`.

## Start with these

| I want to | Do this |
| --- | --- |
| See my AI agents | **⋯ → Set Up Arrive…** and follow what it says |
| Answer Claude from the notch | Turn on **Answer Claude from the notch** in **⋯ → Connect Agents…** |
| Keep a file | Drag it to the notch |
| See my music | **⋯ → Show Music** |
| See downloads | **⋯ → Show Downloads From Any Browser** |
| Track a command | `./install.sh --command`, then `~/.local/bin/arrivectl run make` |

The [guide](docs/guide.md) covers everything else, including GitHub Actions, Chrome and your own scripts.

## Agents

| Agent | How it was tested |
| --- | --- |
| Claude Code, Codex | In use on a Mac |
| ZCode, OpenCode | The real tools with a made-up model, on a Mac |
| Qwen Code, Gemini CLI, Copilot CLI, Kimi Code | The real tools with a made-up model, on Linux |
| Antigravity, Qoder CLI, Droid, Kiro CLI, Cursor | **Only with samples from their docs** |

Allow or Deny works with Claude only. Some agents can't say when they need you. [What each one can do](docs/compatibility.md#agents)

## Private by design

Everything stays on your Mac. Arrive has no account and no analytics, and it never answers an agent by itself. The app itself goes online only for the optional GitHub Actions watcher. [Read the details](docs/privacy.md).

## Status

Arrive is an early preview, tested on one Apple silicon MacBook with macOS 27.3. Some features are new and [haven't all been tried by hand](docs/guide.md#what-is-on-and-what-is-tested), and it hasn't run on [older versions of macOS or an Intel Mac](docs/compatibility.md#macs) yet.

## Licence

[MIT](LICENSE) © 2026 Rahul Adya. Arrive includes [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter) under the [BSD 3-Clause licence](ThirdParty/MediaRemoteAdapter/LICENSE).

<details>
<summary>MediaRemoteAdapter license</summary>

```text
BSD 3-Clause License

Copyright (c) 2025, Jonas van den Berg and contributors

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

</details>
