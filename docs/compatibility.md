# Which agents, which Macs

[Back to the README](../README.md)

What Arrive can do with each agent and on each Mac, and how far that has been tested. As of 28 December 2026.

## Agents

Nothing changes until you connect an agent in the setup window or in **Settings → Connect Agents…**.

| Agent | Running | Needs approval | Has a question | Finished | Stopped by you | Tested with |
| --- | --- | --- | --- | --- | --- | --- |
| Claude Code | Yes | Yes, and you can answer from the notch | Yes | Yes | Yes | In daily use on a Mac. Answering: the real tool with a made-up model |
| Codex | Yes | Yes | Yes | Yes | Yes | In use on a Mac |
| ZCode | Yes | Yes, but not yet seen with the real tool | Not tried | Yes | **Never says** | The real tool with a made-up model, on a Mac |
| OpenCode | Yes | Yes | Yes | Yes | Yes | The real tool with a made-up model, on a Mac |
| Qwen Code | Yes | Yes | Yes | Yes | Yes | The real tool with a made-up model, on Linux |
| Gemini CLI | Yes | Yes | Yes | Yes | **Never says** | The real tool with a made-up model, on Linux |
| Copilot CLI | Yes | Yes | Yes | Yes | **Never says** | The real tool with a made-up model, on Linux |
| Kimi Code | Yes | Yes | No | Yes | Yes | The real tool with a made-up model, on Linux |
| Antigravity (app, IDE, `agy`) | Yes | **Never says** | Yes | Yes | Yes | The real app reports on a Mac. The details with samples from its docs only |
| Qoder CLI | Yes | Yes | Yes | Yes | Yes | Samples from its docs only |
| Droid | Yes | Yes, not for its helpers | Yes | Yes | After a minute, as finished | Samples from its docs only |
| Kiro CLI | Yes, without a title | From version 3.4.0 | No | Yes | **Never says** | Samples from its docs only |
| Cursor (app, `cursor-agent`) | Yes | **Never says** | **Never says** | Yes | Yes | Samples from its docs only |

- **On Linux** means: the command-line tool ran there, and we recorded what it sent when a command was allowed and when Escape was pressed. Our tests replay that. It covers approvals, not questions, errors or helpers.
- **Samples from its docs only** means: nobody has seen it work with the real software yet. If you try one, please tell us in an issue.
- Arrive never guesses. Where an agent doesn't say that it needs you, the list of agents tells you.
- Kiro's app, Droid's helpers and Qoder's IDE aren't covered.

### What Connect writes

| Agent | File | Your own hooks in it |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` | Stay |
| Codex | `~/.codex/hooks.json` | Stay |
| ZCode | `~/.zcode/cli/config.json` | Stay. Refused if ZCode's switch for hooks is off and other hooks wait behind it |
| OpenCode | `~/.config/opencode/plugins/arrive.js` | Not touched. The file is only ours |
| Antigravity | `~/.gemini/config/hooks.json` | Stay. Ours is one entry called `arrive` |
| Qwen Code | `~/.qwen/settings.json` | Stay. Refused if `disableAllHooks` is on |
| Qoder CLI | `~/.qoder/settings.json` | The same |
| Gemini CLI | `~/.gemini/settings.json` | Stay |
| Kimi Code | `~/.kimi-code/config.toml` | Stay. Refused if hooks are written in another form |
| Droid | `~/.factory/hooks.json` | Stay. Refused if this file would replace hooks elsewhere, or if hooks are off |
| Cursor | `~/.cursor/hooks.json` | Stay |
| Copilot CLI | `~/.copilot/hooks/arrive.json` | Not touched. The file is only ours |
| Kiro CLI | `~/.kiro/hooks/arrive.json` | The same |

- A changed file is backed up beside itself first. Disconnect removes only what runs Arrive's command.
- Files with comments and links to other folders are refused, not edited. Arrive says so.
- The agent sees nothing: no output and exit code 0, whatever happens. Antigravity expects an answer and gets `{}`.
- Settings folders moved with `COPILOT_HOME`, `QODER_CONFIG_DIR`, `XDG_CONFIG_HOME` and the like aren't followed.

### Stopped tasks

If an agent's process ends, its row ends within a second. Gemini CLI, Copilot, Kiro and ZCode send nothing when you press Escape and stay open. For them:

| | The row says |
| --- | --- |
| A request, after 2 minutes | **Asked for approval 7 min ago.** The mark stays |
| 2 minutes without news after you were in the agent's app | The same, without the mark |
| A request from an app Arrive doesn't know, after 15 minutes | The same, without the mark |
| Working, 5 minutes without news | **No news for 5 min.** The time beside it stops |
| 1 hour without news, and no mark | **Stopped** |

To know that you were in the app, Arrive asks macOS how long ago the mouse or keyboard was last used, and only while such a request is open. It doesn't learn which key or where. With several terminal tabs it can be wrong, but the row still says what was asked and when.

## Macs

Arrive is made for MacBooks with a notch, with macOS 14 or later. The installer stops on other Macs.

| Feature | Needs | Where that is missing | Tested |
| --- | --- | --- | --- |
| Notch panel, hover, stretch | A MacBook screen with a notch | Everything is in the menu bar: icon, count and the same panel | By hand on one 14-inch MacBook. The other sizes as numbers |
| Closed MacBook, external display | — | As without a notch | Automatic tests only |
| Liquid Glass | macOS 26 | A solid look. Also with Reduce Transparency | macOS 27 |
| Files on the notch | A notch for dropping | **Keep Copied Files** still works | By hand on macOS 27 |
| Going to the right terminal tab | Terminal or iTerm2, and Automation access | The app comes forward | Terminal |
| Limits of Claude and Codex | A signed-in account | No line | macOS 27 |
| Downloads | A browser that reports to macOS, files in Downloads or a folder you added | No row | Chrome, Brave, Edge. Not Safari, Firefox or Arc |
| Music with buttons | Music or Spotify, and Automation access | The card without buttons, or no card | macOS 27 |
| Other sound, music wave | macOS 14.2 and audio access | The switch is hidden, the bars stay still | macOS 27 only |
| Titles from any player | The same. It uses a part of macOS that Apple doesn't document | The plain sound card | macOS 27 only |
| YouTube with the extension | Chrome or Brave, Python 3 (part of Apple's tools) | Titles from macOS instead | Chrome |
| Timers, alarms, stopwatch | — | — | Automatic tests |
| Building with `install.sh` | macOS **15.6**, Apple's tools version 26, 1 GB | It says so. The finished app still works | Apple silicon, macOS 27 |

**Not tested yet:** macOS 14, and a 60 Hz screen with a notch. On macOS 15 and 26 only the automatic tests ran, on Macs without a notch.
