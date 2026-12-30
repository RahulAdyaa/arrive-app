# Using Arrive

[Back to the README](../README.md)

Everything Arrive can do, and how to set it up. Commands run from the repository root.

- [Which Macs](#which-macs), and [the zip from a browser](#if-you-download-the-zip-in-a-browser)
- [What is on, and what is tested](#what-is-on-and-what-is-tested)
- [Track your work](#track-your-work): [commands](#terminal-commands), [zsh](#zsh-optional-experimental), [Chrome](#chrome-downloads), [any browser](#downloads-from-any-browser), [YouTube](#youtube-and-youtube-music-in-chrome), [agents](#coding-agents), [GitHub Actions](#github-actions), [your scripts](#your-own-scripts)
- [The notch](#the-notch): [files](#files), [music](#music)

## Which Macs

- **Arrive is for MacBooks with a notch**, with macOS 14 or later. With the lid closed and an external display, it lives in the menu bar.
- **Building it** with `./install.sh` needs macOS **15.6** or later, because Apple's developer tools, version 26, don't run on anything older.
- Some features need more, such as macOS 14.2 for sound. [The whole table](compatibility.md#macs) also says what hasn't been tested yet.

### If you download the zip in a browser

The [one line for Terminal](../README.md#install) avoids this. A browser marks `Arrive.zip` as downloaded, and macOS then blocks an app that Apple hasn't checked. Arrive isn't checked, because that needs a paid developer account. Only go on if you trust this project.

1. Open the zip and move **Arrive** to your Applications folder.
2. Open it. macOS refuses, with a message like “Apple cannot check … for malicious software”. Click **Done**, not **Move to Trash**.
3. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
4. The message comes back once more. Click **Open**.

After that, Arrive opens normally. These steps are from [Apple's page](https://support.apple.com/en-us/102445). **We haven't seen them with Arrive**, so the words on your Mac may differ, and macOS may also ask for your password.

## What is on, and what is tested

As of 29 December 2026. "By hand" means used in the installed app, not only in tests.

| Feature | At first | By hand |
| --- | --- | --- |
| Update from inside the app | On, asks GitHub once a day | Before each release, GitHub's Macs update the real 0.1.1, 0.1.2 and latest version to the new one |
| Files on the notch | On | The first version worked. The new animation and Escape haven't been tried |
| Liquid Glass, headphones' name | On, no switch | The name hasn't been tried with real headphones |
| Claude and Codex rows | Off until you connect them | One click opens a Claude conversation |
| The sign beside the camera, steps, clicks that open the source, guided setup | On | Not tried. Only tested with made-up apps and data |
| Allow or Deny for Claude | Off | Not tried |
| ZCode, OpenCode and [nine more agents](compatibility.md#agents) | Off until you connect them | Not tried. [How each one was tested](compatibility.md#agents) |
| Downloads from any browser, also in folders you choose | On | In use with Brave, before the row got its new look. Chrome, Brave and Edge worked in a separate test, Safari and Firefox weren't tested |
| Music, Now Playing, music wave | Off until you allow them | Switched on and in use |

## Track your work

The commands below use the folder `dist`. `./Scripts/build-app release` builds Arrive into it, from a clone of this repository.

If you installed the finished app instead, add `arrivectl` to `~/.local/bin` with this line, and use `~/.local/bin/arrivectl` wherever a command says `./dist/arrivectl`.

```sh
curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive-app/main/get.sh | bash -s -- --command
```

### Terminal commands

Set the CLI path once in your shell from the Arrive directory. Replace `~/code/my-project` with a project that has a Makefile. The subshell keeps your current directory unchanged.

```sh
arrive_cli="$PWD/dist/arrivectl"
(cd ~/code/my-project && "$arrive_cli" run make)
```

| Command | What it does |
| --- | --- |
| `arrivectl run [--capture-errors] [--] <cmd> [args…]` | Run a command and report its outcome |
| `arrivectl publish [source]` | Read newline-delimited v1 snapshots from standard input. The default source is `cli` |
| `arrivectl pair <source>` | Create or rotate the source’s local credential |
| `arrivectl revoke <source>` | Remove that source’s credential |
| `arrivectl socket-path` | Print the private socket’s location |

For failure details, put `--capture-errors` before the command, as in `./dist/arrivectl run --capture-errors make`. This pipes standard error and can change output formatting. Avoid it for commands that leave background processes running. On a failure Arrive keeps up to 20 lines on this Mac. They can contain sensitive text. Click the text icon on the failed job to read them. Dismissing the job deletes them, and they expire after 24 hours.

### zsh (optional, experimental)

```zsh
ARRIVE_CLI="$PWD/dist/arrivectl"
source "$PWD/Integrations/zsh/arrive.zsh"
```

The hook skips common editors, SSH sessions, interactive shells and development servers. Add executable names with `ARRIVE_ZSH_IGNORE="tool1 tool2"`. Simple foreground commands appear after 10 seconds. Run `arrive-disable` to stop tracking in this shell.

### Chrome downloads

After building Arrive, register the native helper and pair the Chrome source.

```sh
python3 Integrations/chrome/setup.py install
```

In `chrome://extensions`, enable **Developer mode**, choose **Load unpacked** and select `Integrations/chrome/extension`. Keep the extension and build in place. **Arrive Downloads** should have the ID `npgkbkakmekgkmcephclegfddnppdkdd`.

The extension needs no page permissions and skips Incognito. To remove it, run `python3 Integrations/chrome/setup.py remove` and remove the extension in Chrome.

### Downloads from any browser

This is on from the start, and finished downloads leave the list by themselves. **Settings → Files and Downloads → Show Downloads From Any Browser** turns it off. No extension is needed. Arrive uses the progress that browsers report to macOS, for the Downloads folder and up to five more that you add under **Settings → Files and Downloads → Download Folders**. It shows the progress, the end and a button to reveal the file.

- Only files saved directly in one of these folders show. Add a subfolder itself if you save there.
- With a known size the row says how much has arrived, such as "120 of 256 MB" and 47%. Without one it says "120 MB so far" and shows no percentage.
- macOS doesn't say which browser it is. When the row appears, Arrive looks once which open app is writing the file, so that a click can open it. If it finds none, a click shows the file in the Finder.
- If you also use the Chrome extension, you still get one row per file.
- A cancel and a lost connection look the same from outside, so both show as **Stopped**.

### YouTube and YouTube Music in Chrome

Browser music needs Chrome 106 or later. Chrome 105 still supports downloads. With the current build running, register the optional music helper from the project root.

```sh
python3 Integrations/chrome/setup.py install-media
```

1. Load the [same unpacked extension](#chrome-downloads), or reload it if you already use Arrive Downloads. The download helper is optional.
2. Open **Arrive Downloads** in Chrome’s Extensions menu. In the settings tab, choose the sites you want, click **Enable browser music** and approve the selected access.
3. Turn on **Settings → Music and Sound → Show Music** in Arrive. Play a track, then hover over the notch to pause or resume it.

The most recent player wins after a second of playback. Muted tabs, previews and ads are excluded. The card stays visible during a seek or track change for up to three seconds. Controls return when the player is ready. When nothing plays, the most recently paused card stays for up to five minutes. Browser playback never joins a wait group.

**Show Music Wave** measures all Chrome audio while a supported site is playing. Other tabs can affect the bars. YouTube uses red with a white centre and YouTube Music reverses the colours.

Choose **Disable all** in the extension to remove music site access. Run `python3 Integrations/chrome/setup.py remove-media` to revoke the local music helper independently.

<a id="claude-code-and-codex"></a>

### Coding agents

Click Arrive and choose **Settings → Connect Agents…**. The list shows the agents that are on this Mac: Claude, Codex, ZCode, OpenCode, Antigravity, Qwen Code, Qoder, Droid, Gemini CLI, Copilot, Kiro, Kimi Code and Cursor. **Show All Agents** shows the rest. **Settings → Set Up Arrive…** connects all of them with one click.

Then the window shows what is left, one step at a time:

| Agent | What only you can do | How Arrive notices |
| --- | --- | --- |
| Codex app | Click **Open Codex Settings**, choose **Hooks**, then **User config**, and click **Trust all**. Codex lists Arrive’s hooks as “Hook 1”, “Hook 2” and so on | Codex says that they are trusted |
| Codex in a terminal | Start `codex` and choose **Trust all and continue** | The same |
| ZCode, OpenCode, Antigravity, Cursor | Click **Reopen**, if the app was open while you connected it | The app was started after that |
| All others | Nothing. The next new session counts, one that is already open doesn’t | Its first event |

A row says **Working** only after a real event has arrived. If you close the window early, the open notch keeps one line, such as "Codex: one step left". **Show** opens the window again and **×** puts the line away. If you install another agent later, the notch offers it once.

If an agent keeps a to-do list, its row says "3 of 7 steps" with a small ring. Arrive counts the entries and never receives their text. Kiro and Antigravity don’t send such a list. A command that hasn’t ended after a minute shows as "Command not finished: npm install". It may be waiting for you, or just take long. Arrive can’t tell.

Hover for the three most relevant sessions. Click Arrive for all of them. If the app that needs you is already in front, you’ll see just the amber mark. If you miss an alert, Arrive calls again: after 5, 15, 30 and 60 minutes while an agent waits for you, and after 5 and 30 minutes for a result you haven’t looked at. **Agent Sounds**, **Remind Me Again** and **Show Agent Titles** are independent switches.

When Arrive can identify the host app, **Open** takes you back to answer there. In the Claude and Codex apps, a click on a row or **Open** leads to that conversation. A terminal may ask for Automation access to select the tab. Opening a Codex wait clears its mark without answering the request. Desktop hook delivery is still being tested.

To wait for a build and a code review together, select both rows and choose **Wait for Both**. If the build finishes while the agent needs permission, the notch stays at **1 of 2 ready**. Use **Open** to answer in the agent’s app. A follow-up message while the review is running stays in the group. When the review ends, the card says **Everything has finished** and the notification says **Both have finished.** An agent can end a turn with a question or an unfinished task. Muting the group leaves requests for input on.

When an agent and a player share the notch, use **Play** or **Pause** beside the track title. Click the title to open the full panel. A waveform means the player has no available controls.

**Allow or Deny** works with Claude only and is off by default. Turn on **Answer Claude from the notch** under **Settings → Connect Agents…**, then start a new Claude session. The card shows the full request with **Deny**, **Allow** and **Open**. If a request is too long for the card, you can only open it. You can still answer in Claude. The first answer counts. See [the rules](agents-v1.md#answer-from-the-notch).

All others only report what they are doing, and some don’t say when they need you. See [what each one can say](compatibility.md#agents).

**Usage limits** are off by default. Under **Settings → Connect Agents…**, turn on limits for Claude or Codex. Hover for five-hour usage and the reset time. The notch briefly stretches without sound above 90%. Open the panel for more detail, including weekly usage above 70%.

Codex reports through its local app server. Claude needs status-line data from Claude Code. Enabling Claude limits backs up its settings and preserves an existing status command. The time beside Claude tells you when Arrive last received a reading. Turn the switch off or disconnect to restore the command.

See [Agent events v1](agents-v1.md) for backups, disconnecting and how waits are detected.

### GitHub Actions

Pair the source once. Repeating this step rotates the local credential.

```sh
./dist/arrivectl pair github.actions
```

For a private repository, [store a read-only token in Keychain](../Integrations/github-actions/README.md#set-up-read-only-access). Replace `OWNER/REPO` and `RUN_ID` with the repository and the number after `/actions/runs/` in the run URL. Keep the watcher open.

```sh
./dist/Arrive.app/Contents/MacOS/ArriveActions OWNER/REPO RUN_ID
```

Keychain mode normally checks every five seconds. For anonymous access to a public run, put `--public` before `OWNER/REPO`. That mode checks every 75 seconds for up to two hours. Ctrl-C stops tracking locally and leaves the workflow running.

### Your own scripts

Try the [Bash, Python or Node examples](../Integrations/examples/README.md). To simulate a four-batch export, pair the Bash source once, then run the script.

```sh
./dist/arrivectl pair example.bash
/bin/bash Integrations/examples/bash.sh
```

The script sends one newline-terminated [v1 snapshot](activity-v1.md) per update to `./dist/arrivectl publish example.bash`. Generate a fresh lowercase UUID per job and keep it across updates. A snapshot halfway through an export looks like this.

```json
{"v":1,"type":"activity","source":"example.bash","id":"0ed55b30-0600-42d1-a802-5a0a38b2fe2e","seq":3,"title":"Export","state":"running","progress":0.5,"startedAt":"2026-12-22T09:00:00Z","updatedAt":"2026-12-22T09:00:08Z","eta":null,"action":null}
```

## The notch

### What a click opens

| On the notch | A click opens |
| --- | --- |
| An agent | Its conversation in the Claude and Codex apps, its tab in Terminal and iTerm2, otherwise its app |
| A command | The terminal it runs in, with its tab in Terminal and iTerm2 |
| A download | Its browser while it runs, the file in the Finder when it’s done |
| A GitHub Actions run | Its page on GitHub |
| A song | The player |
| A call or another sound | The app that makes it, such as WhatsApp, FaceTime or Zoom. For a browser, the browser and not the tab |
| A file you keep there | The file in the Finder |
| A timer, an alarm, the stopwatch | Arrive’s own panel |

This also works for apps that are hidden, in the Dock or on another desktop. Arrive never starts an app that has quit. Then, and where it can’t tell the source, a click shows the panel. Buttons in a row keep their own action. The signs left and right of the camera can be clicked too.

### Timers, alarms and the stopwatch

Open Arrive and choose **Timer** for a 5, 10 or 25 minute preset or a custom duration. Choose **Alarm** for the next occurrence of a local time. When jobs or clocks are listed, these controls move into **+**. You can have up to five timers and alarms. Select a clock in the details panel to include it in **Wait for All**.

Choose **Stopwatch** to start counting up. Pause, resume or reset it in the details panel. Elapsed time includes sleep and time away from Arrive. The stopwatch stays out of wait groups and never rings.

Timers and alarms ring only while the Mac is awake and Arrive is running. A deadline that passes during sleep rings on wake. After a relaunch, future clocks resume and missed clocks appear silently. Use **Stop** or click Arrive in the menu bar to silence the current clock.

### Files

1. Drag a file towards the camera. The notch grows and says **Drop to keep here**.
2. Let go. The file's icon appears with a check.
3. Click the notch to see your files. Drag one out, or use **Drag All**.

<p align="center">
  <img src="images/drop-over.png" width="280" alt="The notch, grown for a file: Let go to keep">
  <img src="images/drop-kept.png" width="280" alt="The notch after a drop: 3 kept, click the notch">
</p>

Arrive keeps a reference to at most 20 files. It doesn't copy, move or delete them. The list is empty again after you quit Arrive. **Settings → Files and Downloads → Keep Copied Files** keeps files you copied in the Finder. **Settings → Files and Downloads → Keep Files on the Notch** turns this off. Photos dragged from Photos and attachments from Mail aren't taken yet.

### Music

Turn on **Settings → Music and Sound → Show Music** to see a track from an already open Apple Music or Spotify app when you hover or click. The song stays for up to five minutes after pausing. On its own it fills the hover, with its cover, time and buttons. With agents or jobs it becomes a strip below them. When the sound comes from headphones or another output, its name appears beside the artist.

macOS may request Automation access for each player. If you decline, song updates from the player can still appear without controls. Arrive never opens a player, downloads artwork or saves a listening history. Turning **Show Music** off stops these player updates.

**Show Music Wave** is a separate opt-in under Show Music. The player icon and five bars extend 34 points on either side of the camera while a song plays. They may cover menu bar items. A click there opens the player. Pause to settle the bars into dots for three seconds. Hover over the camera to open the list, and the bars move there.

On macOS 14.2 or later, Arrive can request audio access to measure the selected player’s output. It calculates five levels in memory and discards the samples. It never uses the microphone, records audio or sends sound anywhere. The bars stay still without access, on older systems or with Reduce Motion on. In Low Power Mode they move with the music too, but are drawn half as often.

On macOS 14.2 or later, **Settings → Music and Sound → Show Any Sound** can also show a card after an app produces two seconds of audible output within three seconds. This includes calls and videos. A muted video alone cannot bring up a card.

Enable **Settings → Music and Sound → Show Now Playing** with **Show Any Sound** on to see the current app’s title, artist, cover, time and buttons when macOS provides them. Back and forward are dimmed when the player doesn't offer them. The cover replaces the player icon in the notch, and the wave takes its colour. Apple Music and Spotify songs get their cover the same way. Hover over the notch or click it to use the buttons. Choose **Not Now** on the offer to dismiss it and keep the menu switch available. A paused card can stay for up to five minutes. When playback resumes, the card stays visible for up to four seconds while sound returns. Apple Music, Spotify and supported Chrome pages keep their existing controls.

macOS directs playback commands to its current player. Arrive checks the player, process, item and enabled command again before sending. If the current player changes, the card can lose its button. A switch in the short interval after the check can still redirect a command. The adapter uses an unofficial macOS interface that can stop working after an update. Arrive drops a slow or failed command without retrying it. If the stream exits unexpectedly or three commands fail in a row, Arrive keeps the ordinary sound cards until the next launch.

| State | What you see | When |
| --- | --- | --- |
| **Rest** | The camera cutout at its usual size | Between events when the music wave is hidden |
| **Stretch** | A status icon and label beside the camera, with a job name and optional action below | Progress milestones, eligible downloads, results and group updates |
| **Hover** | Up to three jobs, their progress and a group card | Rest the pointer on the camera for 100 ms |
| **Drop area** | A place for the file you are dragging | Drag a file near the camera |

The open notch and the panel are glass on macOS 26 or later. With **Reduce Transparency** or an older macOS, they are solid, as in the pictures of jobs here.

<p align="center">
  <img src="images/stretch-group.png" width="300" alt="An orange hourglass shows 1 of 2 ready, with npm test complete and make still running">
</p>

Jobs with measured progress can stretch the notch at the start and as they cross 25%, 50% and 75%. Chrome downloads appear in the list immediately and normally stay quiet for the first five seconds unless they exceed 50 MB. Failures still alert.

Blue means running, green means done, red signals a failure or incomplete group, and orange means waiting. **Reduce Motion** replaces the notch animations with a short fade. Enable macOS notifications under **Settings → General → Notifications** in the details panel.
