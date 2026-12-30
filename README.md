<div align="center">

<img src="docs/images/readme/icon.png" width="112" alt="The Arrive icon: a white letter A with a green pill across it">

# Arrive

**Everything happening on your Mac, in the notch.**

For MacBooks with a notch. See your AI agents, builds, downloads and music at a glance.<br>
Arrive tells you when something finishes or needs you, so you can stay in the app you're using.

![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-12161f?style=flat-square) ![Swift 6](https://img.shields.io/badge/Swift-6-12161f?style=flat-square) ![Runs locally](https://img.shields.io/badge/runs-locally-12161f?style=flat-square) ![MIT licence](https://img.shields.io/badge/licence-MIT-1fbf9c?style=flat-square)

[Features](#features) · [Install](#install) · [What’s next](#whats-next) · [Guide](docs/guide.md) · [How it works](docs/how-it-works.md) · [Privacy](docs/privacy.md)

<img src="docs/images/readme/macbook.png" alt="A MacBook with its notch open: Claude wants to run a command and needs you, Codex is writing the launch notes, and a download is at 66 percent" width="100%">

</div>

## Features

- **Your AI agents, live.** See what Claude, Codex and [eleven other agents](#agents) are working on, and which one needs you. If you miss it, Arrive reminds you again.
- **Answer from the notch.** Read Claude's full request and click Allow or Deny without switching apps. You turn this on in **Settings → Connect Agents…**.
- **Downloads from any browser.** Name, size, progress and time left, as far as the browser shares them with macOS. Tried with Chrome, Brave and Edge.
- **One click to the source.** Click an agent, a download, a song or a call to open the app it comes from.
- **Your music.** Cover, time and buttons for Spotify, Apple Music, YouTube and more.
- **A place for files.** Drop a file on the notch and drag it out where you need it.
- **One alert for everything.** Pick a build, a download and an agent, then click **Wait for All**.
- **Timers, alarms and a stopwatch**, always one click away.

<img src="docs/images/readme/features.png" alt="Five views of Arrive: answering Claude with Allow or Deny, agents and a download with its progress, one alert when three things are ready, controlling music, and dropping a file on the notch" width="100%">

## What it does

You start an agent, a build or a download, then keep checking whether it's done. Arrive checks for you.

<img src="docs/images/readme/steps.png" alt="Three steps. Working: a small sign beside the camera. Needs you: the notch grows and says why. Done: it tells you once, then shrinks back." width="100%">

Point at the notch at any time to see what's running, and click it for the full list. With the lid closed and an external display, Arrive waits in the menu bar.

<div align="center">

<a href="docs/images/readme/launch.mp4"><img src="docs/images/readme/launch.avif" alt="Arrive's launch video: you stop asking whether it's done, and the notch shows your agents and downloads, asks for Claude's Allow, sends one alert for three jobs, keeps files and plays music" width="100%"></a>

[Watch with sound](docs/images/readme/launch.mp4) (48 seconds)

</div>

## Install

**1. Open Terminal** (press ⌘ Space, type `Terminal`, press Return).

**2. Paste this line and press Return:**

```sh
curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive-app/main/get.sh | bash
```

**3. Connect your agents.** Arrive opens a window with the agents it found. Click **Turn On** to connect them. Music and downloads are ticked too, so untick what you don't want. If a step is left that only you can do, such as trusting Arrive in Codex, the window tells you what to click.

**4. Start a new agent session.** It appears in the notch.

You need a **MacBook with a notch**, the black camera cutout at the top of the screen, and macOS 14 or later. Many MacBook Pro models since 2021 and MacBook Air models since 2022 have one. On other Macs the installer stops and changes nothing. You don't need developer tools or a password. macOS may ask for permission when a feature first needs it.

| To | Do this |
| --- | --- |
| **Update** | Arrive tells you when a new version is out. Click **Update**. Your settings stay. If that ever fails, or on 0.1.0, which has no such button, paste the line above once more. |
| **Remove** | `curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive-app/main/get.sh \| bash -s -- --uninstall` |
| **Read the script first** | [get.sh](get.sh) is short. It downloads the app from the [latest release](https://github.com/RahulAdyaa/arrive-app/releases/latest). |

Arrive isn't checked by Apple, because that needs a paid developer account. If you download the zip in a browser instead, [macOS blocks the first start](docs/guide.md#if-you-download-the-zip-in-a-browser).

<details>
<summary><b>Build it from source</b></summary>

You need macOS 15.6 or later and Apple's free Command Line Tools, version 26 or later.

```sh
git clone https://github.com/RahulAdyaa/arrive-app.git
cd arrive-app
./install.sh
```

To update, run `git pull` and `./install.sh` again. To remove Arrive, run `./install.sh --uninstall`.

</details>

The [guide](docs/guide.md) covers every feature, including your own scripts, GitHub Actions and Chrome.

## Agents

**Claude Code, Codex, Antigravity, ZCode, OpenCode, Qwen Code, Gemini CLI, Copilot CLI, Kimi Code, Qoder CLI, Droid, Kiro CLI and Cursor.**

Allow or Deny works with Claude only, and some agents can't say when they need you. Qoder, Droid, Kiro and Cursor haven't been tried with the real tools yet. [See what each one can do and how it was tested](docs/compatibility.md#agents).

## Private by design

Everything stays on your Mac. Arrive has no account and no analytics, and it never answers an agent by itself. The app itself goes online for two things: once a day it asks GitHub for the newest version, which you can switch off, and it reads your GitHub Actions if you set up that watcher. [Read the details](docs/privacy.md).

## What's next

Arrive is an early preview. This is what's still to do:

- [ ] Try Qoder, Droid, Kiro and Cursor with the real tools
- [ ] Test on macOS 14 and on more MacBooks with a notch
- [ ] Test calls and downloads with more apps and browsers
- [ ] Show iPhone calls in the notch

Want to help? Try Arrive with your agent and [tell us what happened](https://github.com/RahulAdyaa/arrive-app/issues). Reports from agents and Macs we haven't tested help the most.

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
