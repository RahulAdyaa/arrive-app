# Privacy and security

[Back to the README](../README.md)

- **Local activity updates.** Arrive has no analytics or HTTP listener. The optional GitHub Actions watcher contacts GitHub to read the run you specify.
- **Private socket.** Arrive restricts the socket to its owner (`0600`), checks the connecting user ID and authenticates each source separately.
- **Job labels.** The wrapper sends the executable name without arguments or paths. Chrome sends the file name without a folder or URL. Turning off **Show download file names** masks names in the interface. They still reach Arrive in memory.
- **Browser music.** A separate local connection carries the selected site, optional title and artist, playback state and temporary control information. Arrive keeps no song history. URLs, artwork, browser identifiers and audio stay out of these messages.
- **Now Playing.** With your permission, a local helper reads playback information reported by macOS while the display is awake. This can include browser media. Arrive keeps the title, artist, time and the last two covers in memory and never logs them or saves a history. Covers come from macOS. Arrive downloads none. Turn off **Show Now Playing** to keep plain sound cards.
- **Where a click leads.** When a command’s first message arrives, Arrive looks which app and terminal tab it runs in. For a download from macOS, it looks which open app is writing that one file. Both stay in memory, and Arrive reads nothing else from those apps.
- **Steps and commands.** From an agent’s to-do list Arrive gets two numbers, never the text. The name of a command that doesn’t end is sent only if it is on a short list of known tools, such as `npm install`, and never with other arguments or paths.
- **Codex.** After you connect it, Arrive asks Codex itself, on this Mac, whether you trusted the hooks. It never writes that decision.
- **Agents.** Connecting edits the selected agent’s hook settings and backs up existing settings beside the file. OpenCode, Copilot and Kiro get a file of Arrive’s own instead. To see which agents are here, Arrive checks whether their apps, programs or settings folders exist, and lists the names of installed Node versions. While a request from ZCode, Gemini CLI, Copilot or Kiro is open, it asks macOS how long ago the mouse or keyboard was last used, never what was typed or clicked. Titles can contain the first line of a prompt. Arrive keeps them in memory.
- **Allow or Deny.** Only with this switch on, Arrive receives the full text of Claude's requests. It holds a request in memory until it ends. It sends an answer only when you click one.
- **Files on the notch.** Arrive learns from macOS when you press or drag the mouse in other apps, never about keys. It reads which files you dragged only after the drop. Names and paths are never saved.
- **Browser downloads.** Unless you turn off **Show Downloads From Any Browser**, Arrive receives file names and sizes from macOS, for the Downloads folder and the folders you add. It doesn't open a file or save a file's name. It saves the paths of the folders you add, on this Mac only.
- **Time estimates.** Arrive stores durations under a hash of the tool, recognized task words and working directory in an owner-only file. Clear the history from **Options (⋯) → Clear Time Estimates**.
- **Error capture.** Opt-in previews can contain sensitive text. Dismissing a job deletes its file. Previews expire in Arrive after 24 hours and the app checks for expired files at launch, hourly and on wake.
- **GitHub access.** The authenticated watcher reads the token from Keychain, makes read-only requests and refuses redirects.
