# Agent events v1

Arrive can watch Claude Code, Codex, ZCode, OpenCode and [nine more agents](compatibility.md) on this Mac. The hooks report events, and you answer in the agent's own window. Arrive answers a Claude request only when [Allow or Deny](#answer-from-the-notch) is switched on and you click a button.

## Connect and disconnect

Choose **Settings → Connect Agents…** in Arrive. Connect each source separately. Open at Login is optional. In Codex, open **Settings → Hooks → User config** and click **Trust all**, or trust Arrive’s hooks one by one if other hooks are listed there. Start a new session if the existing one has already loaded its settings. **Connected** lists only places from which this running receiver has seen a valid event. A generic hook or command-line label means the GUI host could not be identified.

| Provider | User settings | Additional step |
| --- | --- | --- |
| Claude | `~/.claude/settings.json` | Optional wait confirmation through `claude agents --json` |
| Codex | `~/.codex/hooks.json` | Review the hook in Codex |
| ZCode | `~/.zcode/cli/config.json` | Quit and reopen ZCode |
| OpenCode | `~/.config/opencode/plugins/arrive.js` | Quit and reopen OpenCode |
| Nine more | [One table](compatibility.md#what-connect-writes) | What the row says |

**ZCode** has one switch, `hooks.enabled`, for every hook in the file, and it starts off. Arrive turns it on only if no other hook is waiting behind it. Otherwise it changes nothing and says so. ZCode's hooks run in the foreground, because its background hooks overtake each other. It has no hook for a turn you stop yourself, so its row says "No news" after five minutes and stops after an hour. A request keeps its mark until you have been to the app ([Stopped tasks](compatibility.md#stopped-tasks)). An approval says nothing until the tool ends, so opening the row clears its mark, as it does for Codex.

**OpenCode** has no hook settings. Arrive adds [one plugin file](../App/OpenCodePlugin.swift) that works in versions 1 and 2, and Disconnect removes it. The plugin sees commands and prompts but passes on only the session, its title and folder, the tool's name and IDs. A custom `XDG_CONFIG_HOME` isn't supported. Nothing in OpenCode waits for the plugin, so its reports may take up to a second.

Neither of these agents gives Arrive usage limits.

**The nine others** name their events and fields differently. [AgentPayload](../Sources/ArriveIPC/AgentPayload.swift) turns each into the names below before anything is read, and drops what no row can show.

[Connection code](../App/AgentConnection.swift) validates JSON and preserves the order of existing entries. Before replacing an existing file it saves a private sibling named `<filename>.arrive-<UUID>.bak`. These backups can contain other settings. Treat them as private. Invalid data and unsafe file types stop the edit. A new settings file starts with Arrive's hooks only. Disconnect removes matching Arrive commands, forgets that provider's rows and stops listening when no provider is connected. The shared CLI link and backups remain.

The fixed command uses `"$HOME/Library/Application Support/Arrive/arrivectl" agent-hook codex`, or another agent’s name. Connect creates a link to the bundled CLI. Updating the app in place preserves the hook command. Each command suppresses output and ignores errors. Claude and Codex hooks run asynchronously except Interrupt and SessionEnd. Each registration has a one-second host timeout.

## From the hook to the notch

1. [The CLI](../CLI/main.swift) starts a 150 ms exit watchdog for a 200 ms overall target. OpenCode’s plugin gets 900 ms. It prints nothing (for Antigravity, the hook command itself answers `{}`) and exits 0 even on malformed input, bad credentials, a missing receiver or a stalled peer. macOS startup time precedes the watchdog.
2. [The hook](../Sources/ArriveIPC/AgentHook.swift) drains standard input until EOF or the watchdog deadline, including when Arrive is closed. It parses only inputs of at most 1 MiB when a receiver is available. It filters the input locally and sends at most one message. It checks the process ancestry for a local owner, the nearest regular app and a terminal. It never reads the transcript.
3. [The receiver](../Sources/ArriveIPC/AgentServer.swift) uses the private Arrive profile, a same-user Unix stream socket `agt.sock`, its own lease `agt.lock` and a separate 32-byte random credential encoded as 64 lowercase hexadecimal characters in `agent-v1.key`. Starting the receiver rotates this credential. A frame is accepted only within ten seconds of its timestamp. Activity v1 and media credentials remain independent. Other processes running as the same user can potentially access the profile.
4. Each connection carries one UTF-8 JSON object of at most 4096 bytes, followed by LF. The receiver sends nothing back to an event. The envelope has integer `v` equal to 1, string `token` and exactly one object, `packet` for a hook, `claudeUsage` for a status-line report or `ask` for a request that waits. Only `ask` may be longer, up to 65,536 bytes. The receiver drops invalid frames and ignores disconnected providers. There is no replay or saved session history.

### Packet fields

| Field | Type and meaning |
| --- | --- |
| `provider`, `session` | Required strings. Provider is a case of `AgentProvider`, such as `claude` or `gemini`. The pair identifies one row. |
| `event`, `at` | Required hook name and Unix timestamp in milliseconds from the local sender |
| `owner` | Required integer PID of the native client, or 0 if unavailable |
| `applicationPID` | Optional PID of the nearest regular app in the sender’s ancestry. Other host names and executable paths stay out of the packet. |
| `application`, `tty` | Optional recognized bundle ID and terminal device of the form `/dev/ttysNNN` |
| `conversation` | Optional ID of the conversation in Claude's own app, `local_` and a lowercase UUID. The hook reads it from `CLAUDE_CODE_HOST_SESSION_ID`, and only if that app itself started this Claude. A Claude in a terminal, or one started by another Claude, may have inherited the variable, so it is ignored there. Kept in memory only. |
| `project`, `title` | Optional folder basename and session title. The prompt's first line can supply a missing title. Each label is capped at 60 characters. Follow-up prompts of one or two words keep the previous title while the session is in memory. Folders made up by the apps, such as dated Codex folders and Claude scratch folders, are left out. For a Claude worktree the repository's name is used. |
| `tool`, `reason` | Optional recognized tool name and notification type |
| `turn`, `request`, `helper`, `task` | Optional IDs used for matching, ordering and task counts |
| `completed` | Optional Boolean for a known task |

IDs use 1–128 ASCII letters, digits, hyphens or underscores. [AgentPacket](../Sources/ArriveIPC/AgentPacket.swift) defines the complete lists of accepted events, tools and reasons. Claude and Codex report session, prompt, tool, permission, helper, stop and interrupt events. ZCode has no helper or interrupt events. Claude also reports notifications, denied permissions, tool and turn failures, elicitation and task changes.

The sender drops unrecognized tools and reasons. It never forwards raw tool inputs, commands, answers or full working directories. The title filter rejects path separators, common secret patterns and shell syntax. It cannot recognize every sensitive phrase. Turn off **Show Agent Titles** to hide titles on screen. Titles exist only in memory. The hook and app do not save or log event payloads.

A row, an alert and a group use the same name: the title, else the folder, else “Claude chat”, “Codex chat” and so on. With a title, the folder moves to the second line. With titles off, alerts show the folder too.

## Answer from the notch

Off until you select **Answer Claude from the notch** in **Settings → Connect Agents…**. It adds a second hook, `arrivectl agent-ask claude`, for `PermissionRequest` only. Claude only, because its own prompt keeps working while a hook waits.

- [The hook](../Sources/ArriveIPC/AgentAsk.swift) sends the tool, its whole input and the folder, then waits up to ten minutes. This text can hold commands and file contents. It stays in memory until the request ends and is never logged or saved.
- [The card](../App/AnswerCard.swift) shows all of it, or offers only **Open** if it doesn't fit. Characters that hide or reorder text appear as their code, such as ⟨U+202E⟩. Requests over 65,536 bytes, questions, plans and requests from helpers get no card. Claude hides a helper's question until the hook ends, so the hook doesn't wait there.
- Allow and Deny ignore clicks for half a second after a card appears or moves. They have no keyboard shortcut.
- An answer carries the request's own ID and works once. If you allow in Claude first, Claude keeps the hook waiting. Arrive drops the card once a tool event or `claude agents --json` shows that Claude has moved on, within about two seconds, or ten after two minutes.
- Closing the panel, quitting Arrive, a time limit, a crash or a malformed answer print nothing. Claude's own prompt then decides.
- Scripts and `claude -p` never wait. Claude marks those with `CLAUDE_CODE_ENTRYPOINT=sdk-…`, which isn't documented.

## Usage limits

Connect an agent, then select **Show Codex usage limits** or **Show Claude usage limits** in **Settings → Connect Agents…**. These switches are independent and start off. Closing Arrive discards readings. Connecting alone leaves Claude’s status line alone.

- **Codex** uses the local [app server](https://learn.chatgpt.com/docs/app-server#account-and-authentication) over standard input and output. [The reader](../App/CodexLimits.swift) initializes a short session and asks for `account/rateLimits/read`. It accepts the Codex bucket with explicit 300-minute or 10,080-minute windows. It makes no direct account requests and reads no sign-in files. It checks at most once every five minutes while the hover or details panel is open or an agent is working. It cancels the request on sleep or when demand ends. Readings disappear after five minutes or at reset, whichever comes first. Isolated builds skip the real server.
- **Claude** reports the [status line](https://code.claude.com/docs/en/statusline) fields `rate_limits.five_hour` and `rate_limits.seven_day`. Enabling this switch backs up the user settings. If a command is already configured, a [filter](../CLI/ClaudeStatusLine.swift) forwards its original standard input and leaves the command in charge of display and exit status. It closes its output before it contacts Arrive, so the command never waits for Arrive. Otherwise the command runs silently. Disabling the switch or disconnecting unwraps the current command. A replacement from another tool takes precedence. Arrive refuses an ambiguous partial edit. Disconnecting always removes the hooks. If the status line can't be restored safely, Arrive leaves it and says so.
- [The usage message](../Sources/ArriveIPC/UsageSnapshot.swift) carries a local receipt timestamp and only percentages and reset times. It uses the same authenticated socket as the agent hooks. It cannot create a session or approve a request. Claude’s last report stays visible with its time until each window resets. The desktop app may never supply a report. Without an eligible report the line stays hidden, and the switch says that no reading has arrived yet.

The [hover view](../App/AgentUsage.swift) shows at most two agent rows when limits are visible. Click to see the complete list. Hover shows one short line per provider, with the weekly figure only above 90% or when there is no five-hour figure. The panel shows it above 70%, along with the time of Claude's last report. A first reading above 90% produces a two-second silent warning once per window until reset. Simultaneous crossings in one report share a warning. No macOS notification is sent. The figures describe the provider’s account windows across sessions.

## Wait for All

Click Arrive and use the checkboxes to select at least two active rows. You can combine agents with each other, with a command or with a download. Hover over the notch to group the current selection directly. **Dismiss Group** stops tracking the group and leaves the work running.

- A follow-up in the same chat while an agent is working or waiting keeps its place in the group. A new prompt after the turn ends starts outside the group.
- An agent that needs input stays pending. **Open** brings the host forward, at the [exact conversation](#where-a-click-leads) if it is known. Answering or clearing the amber mark does not count as success.
- The group bell controls the finish alert. Requests for input still follow **Agent Sounds** and the usual foreground rules. A grouped turn skips its separate finish card.
- Arrive keeps the outcome after the finished row disappears. A failed, interrupted or disconnected turn leaves the group incomplete. A later prompt cannot change that outcome.

For groups that include agents, **Everything has finished** means the selected work ended. The agent might have stopped to ask a question. Only groups made up entirely of successful jobs use the word “successfully”.

[HubCore](../Packages/HubCore/Sources/HubCore/HubStore.swift) keeps a random key and outcome for each grouped agent in memory. Group membership adds no agent titles or session IDs to job records, activity history or the [activity protocol](activity-v1.md). The job heartbeat timeout does not apply to agents.

## Where a click leads

A row and its **Open** button do the same. [AgentOpen](../App/AgentOpen.swift) builds a link only from a checked ID and hands it to the app that runs the session, not to whichever app is registered for it.

| Session | Opens |
| --- | --- |
| Claude app, also when started by Remote Control | `claude://claude.ai/epitaxy/<conversation>`, the form Claude's app gives out itself. Anthropic doesn't document it |
| Codex app | `codex://threads/<session>` |
| Terminal, iTerm2 | The tab, by its `tty` |
| Anything else, or no valid ID | The app comes forward. The row says "Opens …" and a card then names the chat. |

macOS reports success even if the app ignores the link. Then the app still comes forward. Never use `claude://resume`: it [copies the conversation](https://github.com/anthropics/claude-code/issues/80773).

## What triggers an alert

- Arrive checks Claude’s session identifier, status and reason in `claude agents --json`. A matching `waiting` confirms the request immediately. Any other matching status can clear it only after a second. Arrive samples early busy results again at that point. If there is no matching session or the list is unavailable, the mark appears after 300 ms unless a newer event resolves the request.
- For Claude, Arrive looks in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, then tries the live session owner’s native Claude executable. It rechecks pending waits every two seconds for the first two minutes, then every ten seconds and after wake.
- When Claude finishes the requested tool, the mark clears. If another tool starts or finishes in the same scope, Arrive keeps the mark while it requests a fresh listing. A matching `waiting` keeps it. A missing session or unavailable list clears it on this specific check. A busy result still gets the one-second grace period. An older poll cannot resolve the new check.
- Codex candidates wait 300 ms for an answer. Each call ID is tracked separately. For permission hooks without an ID, Arrive groups repeats from the same tool and scope within one second of the first request. A later request starts a new wait even if an earlier command is still running. After **Open**, the next permission request can alert immediately under the usual 300 ms rule.
- With "Approve for me", Codex answers its own requests, but tells hooks about each one first and never says who answers ([28833](https://github.com/openai/codex/issues/28833)). Only its transcript says so, and the hook doesn't read that. So Arrive learns it: if a request ends while Codex was never in front, nobody had to answer, and the next requests of that chat call only after 45 seconds. Questions still call after 300 ms. If a request does call after 45 seconds, the chat starts again without that. The first request of each chat after Arrive starts still calls. Kept in memory only.
- A Codex wait without an ID clears when the last open call of that tool finishes or the turn moves on. It can also clear if the host app has been in front since the wait began and the same parent or helper starts a tool more than one second after the initial request. This grace period protects requests that reach Arrive before their own tool starts. In an unshared terminal session a persistent new child process can clear the mark for a lone command. These signals only affect the mark. Arrive never sends an answer.
- A helper cannot clear its parent’s wait. Arrive checks the owner’s PID and birth time to detect reuse. Ownerless sessions expire after ten minutes of silence. Finished rows remain available for one minute, or longer as described below.
- If the host app is frontmost, only the row and amber mark appear. Otherwise a five-second alert opens. A single sound covers simultaneous waits. **Agent Sounds** controls it independently of job notifications. If it still waits, Arrive calls again after 5, 15, 30 and 60 minutes, with the same sound. For Claude that goes on until its own list says that nothing waits. Other agents have no such list, so one visit to their app ends the reminders, and without an identified host there are none. A turn over a minute that finished stays in the list for up to an hour, until somebody uses the agent’s app or opens the row. Arrive calls again for it after 5 and 30 minutes. One call covers several agents, five minutes pass between two calls, and while nobody has used the Mac for two minutes they wait. **Remind Me Again** turns all of this off. A new request can alert again. The three-second finish card for turns over a minute is silent. A ringing alarm keeps its Stop button first.
- **Open** targets the nearest regular app. It uses a validated thread link in the Codex app and tries to select the matching terminal tab in Terminal or iTerm2. If macOS denies Automation access, the terminal stays in front. Without an identified host, there is no Open button.
