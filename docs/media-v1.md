# Media v1 · Chrome playback

How the Chrome extension tells Arrive what is playing. [Activity v1](activity-v1.md) stays frozen. A media update affects only the music card and, if separately enabled, the wave. It never creates a job, changes a wait group, stretches the notch, prevents sleep or sends an alert.

## What leaves Chrome

Only the winning browser player is published. A snapshot contains a fixed site code, play state, optional title and artist, supported controls and short-lived routing fields. Arrive uses Chrome’s installed icon. **The wave measures all sound from Chrome, including other tabs.** Show that disclosure before enabling the wave. Never start a Chrome tap without a currently eligible, playing site. The protocol sends no audio or levels.

Use one allowlist to generate the four `optional_host_permissions` patterns, content-script matches, worker mapping, host validation and app source mapping. Require an exact HTTPS origin on the default port. No wildcard subdomains.

| Host | Wire value | Wave |
| --- | --- | --- |
| `www.youtube.com` | `youtube` | Red with white centre |
| `music.youtube.com` | `youtubeMusic` | White with red centre |
| `open.spotify.com` | `spotify` | Spotify green |
| `music.apple.com` | `appleMusic` | Apple Music pink-red |

The site code never identifies a native desktop process. For instance, `spotify` on this connection means the web player in Chrome. Native VLC, IINA and Amazon Music are separate, local decisions outside this protocol.

## Opt-in and observation

1. Leave downloads and Reveal available with zero site permissions. A user presses **Enable browser music** in the extension, chooses sites, then grants only those HTTPS hosts and the scripting capability. A denial leaves the current download registration and tracker untouched. Never request `tabs`, `<all_urls>`, browsing history, microphone or tab capture. Keep `incognito: "not_allowed"`. Follow [Chrome’s optional permissions flow](https://developer.chrome.com/docs/extensions/reference/api/permissions).
2. Register a packaged, top-frame content script for granted sites only. Keep DOM observation and controls in the [isolated world](https://developer.chrome.com/docs/extensions/develop/concepts/content-scripts). Read the site’s primary HTML media element and, when available, just `navigator.mediaSession.metadata.title` and `.artist`. Missing or inaccessible fields are omitted. Never inspect artwork, the document title or arbitrary page text to fill gaps. No page-provided code or message may issue a native command.
3. Bind a runtime port to the actual extension sender, top frame, current document and permitted origin. Derive the site in the worker. Reject stale documents, incognito senders and mismatches. Keep Chrome tab, frame and document IDs inside the worker. Require document binding for media and disable just media if unavailable on older Chrome versions. [Chrome’s scripting API](https://developer.chrome.com/docs/extensions/reference/api/scripting) documents document targeting from version 106. Retain the current download minimum.
4. Require advancing, unmuted playback with volume above zero. Exclude muted tabs, hover previews, ads and background thumbnails. Check the site’s primary player and ad state locally. If the adapter cannot distinguish an ad or preview, publish nothing. A paused card must come from previously eligible playback. Never qualify a card from cached metadata alone.
5. Derive play order from local transitions into playing. A new candidate needs one continuous second of eligible playback. Keep the previous winner through that interval if still valid. A resume starts a new interval. A metadata refresh, heartbeat or track change during continuous playback does not. Pick the most recent eligible start across tabs. If that tab ends, fall back to the latest remaining playing candidate. With no playing candidate, retain the most recently paused card for at most five minutes. Duplicate pause reports never extend that limit.

## Transport and trust boundary

Open an independent `chrome.runtime.connectNative("local.arrive.media")` port from the extension worker. It uses a separate bundled `ArriveMediaHost` with its own manifest, install and revoke actions. Use the exact existing extension origin `chrome-extension://npgkbkakmekgkmcephclegfddnppdkdd/` in both the manifest and launch-argument check. Keep `local.arrive.downloads`, its worker port, host, credentials and IndexedDB records unchanged. An unavailable media host disables music alone.

Use [Chrome native messaging framing](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging) on stdio, a four-byte native-endian unsigned length and that many bytes of UTF-8 JSON. On the app side use one UTF-8 JSON object per LF-terminated line on a separate AF_UNIX stream named `med.sock` in Arrive’s private directory. The basename fits the existing `hub.sock` path budget. Validate the actual path length. Apply the [existing local socket protections](activity-v1.md#local-transport) independently, including same-user peers, directory mode `0700`, socket and key mode `0600`, separate lock and identity checks, and refusal of unsafe paths. No TCP listener.

Only the native host authenticates to the app. Pair explicitly with a separate, revocable 32-byte random key stored in `media-v1.key`. The activity pairing mechanism cannot create or read this key. The first socket frame must have exactly `v`, `type`, `source`, `token` with values `1`, `hello`, `chrome.media` and 64 lowercase hexadecimal digits. Reply with exactly `v: 1`, `type: ready`, `source: chrome.media`. Reject all other traffic until authentication succeeds. Neither handshake frame crosses stdio. Never expose the key to Chrome, a page, logs or examples. On revocation close live sessions and clear their cards. A string claiming `chrome.media` on the activity socket has no media authority.

## Frames after authentication

The examples use invented metadata and show individual frames outside a full session. The host validates and reconstructs frames from permitted fields in both directions. All payloads include integer `v` equal to 1, `source` equal to `chrome.media` and exactly one of these four types.

**Worker → app · snapshot**

```json
{"v":1,"source":"chrome.media","type":"snapshot","seq":17,"id":"7509bfa2c27e48668459b79952ced813","site":"youtube","state":"playing","ageMs":2400,"title":"Evening Trains","artist":"North Window","controls":["pause"]}
```

- `seq` increases across snapshots and clears on a connection. Start at 1. Gaps are allowed. Ignore stale or duplicate sequence numbers without renewing any deadline.
- `id` is 128 random bits as 32 lowercase hex digits, created by the worker for one eligible player. Bind it to the live document, element and media generation. Rotate on navigation, element replacement, track change or reconnect. Never derive it from a URL, a title or a browser ID. Never reuse an expired route.
- `state` is `playing` or `paused`. `ageMs` is elapsed time in that state from a monotonic clock, bounded to 0…86,400,000 and saturated at the maximum. A fallback to an older tab must retain its original age. Use this relative age to compare Chrome and local starts at receipt. When a site changes tracks without pausing, carry over the playback interval even as the ID rotates. Subsequent updates in the same state cannot refresh start order. Always prefer playing over paused. Avoid switching on ties. Enforce the one-second playing and five-minute pause limits at both ends.
- `controls` is a required array of zero to three distinct values. Allow `pause` only for playing and `play` only for paused. Permit `previous` and `next` only after site-specific reliability tests. Initially omit both. An empty array gives a read-only card. Hide unsupported controls.
- `title` and `artist` are the only optional fields. Limit each to 160 Unicode scalars and 512 UTF-8 bytes after normalization. Use plain, single-line NFC text. Drop missing, empty, overlong, URL-like or unsafe values before transmission. Reject controls, line separators, bidirectional overrides, invalid Unicode and address-like strings at validation. If either field is absent, use the site label or play state for display.

**Worker → app · clear**

```json
{"v":1,"source":"chrome.media","type":"clear","seq":18,"id":"7509bfa2c27e48668459b79952ced813"}
```

Clear only the matching current route on the sending connection. A new snapshot with a different ID atomically replaces the old route. A delayed clear cannot remove its replacement.

**App → worker · command**

```json
{"v":1,"source":"chrome.media","type":"command","id":"7509bfa2c27e48668459b79952ced813","seq":17,"request":3,"action":"pause"}
```

**Worker → app · result**

```json
{"v":1,"source":"chrome.media","type":"result","id":"7509bfa2c27e48668459b79952ced813","seq":17,"request":3,"status":"ok"}
```

This command refers to the displayed snapshot before the example clear. Send only on a user click. The app checks the current connection, ID, sequence and advertised action. The worker checks all four again and rechecks permissions, document, element, media generation and state before acting. Call the element’s explicit `play()` or `pause()` locally. Never use a global media key or guess another tab. No focus change or automatic retry. Report only `ok`, `stale`, `unsupported` or `failed`. Send a fresh observation after success. Only observations change the displayed play state.

`request` increases per connection. Allow one command in flight per route, expire it after two seconds and ignore late or mismatched results. Reject repeated requests without repeating the action. Reject an unadvertised action even if valid for the site.

## Limits and disappearance

- Set a **4,096-byte maximum** per JSON object on both links, excluding framing. Reject zero, oversized or incomplete frames before unbounded allocation. Use flat objects, exact keys, no duplicates, nulls or coercions. Counters are JSON integers from 1 to 2,147,483,647. Before rollover reconnect with fresh routes. Reject wrong versions, directions, types, sites, enums or value bounds. Close only the offending media connection on malformed input. Never echo the payload.
- Limit each connection to ten frames per second per direction, with a burst of ten. Coalesce repeat snapshots. Never enqueue a history of transitions. Keep at most one current route per connected worker and recompute the app winner across live connections and local players. On a tie retain the current winner.
- Observe the element afresh once a second while eligible. Publish a complete snapshot on transition and every two seconds with a new sequence only from a current observation less than 500 ms old. Drop unsent snapshots once that window passes. Use a four-second monotonic receiver deadline from the last valid snapshot. Never issue heartbeats from a cached snapshot. A frozen page may disappear early. Reconcile from fresh evidence on wake and reconnect.
- On navigation, end, mute, ad, lost permission, port loss or tab close, invalidate the old route and any queued command immediately. Send replacement or clear when possible. Disconnect clears all state owned by that connection. With no further traffic the independent deadline removes stale UI within five seconds. A bridge restart must not renew an old paused card.
- With Show Music off, release media state, disconnect the media receiver and stop the tap. Revoking site access unregisters its scripts, stops current observers and forgets all routes for that origin. Never start the app from the native host. Missing bridge or app is a quiet failure with bounded retry on fresh observations.

## Privacy and acceptance tests

Never transmit page or media addresses, artwork URLs, referrers, history, account or search data, cookies, browser IDs, raw errors or arbitrary page objects. Build a new object from the allowlist at each boundary. Treat metadata as untrusted text even on allowed pages. The field allowlist cannot prove that a site has never embedded personal information in a legitimate song title. Store no song history in preferences, IndexedDB, diagnostics, activity storage or crash breadcrumbs. Discard all ephemeral routes and text on expiry or disconnect.

After a change, test the following with fictional fixtures and then live players.

1. Inspect every outgoing frame for seeded URLs, account names, queries and artwork. Inject unexpected fields, nested metadata, invalid UTF-8, duplicate keys, overlong text, URL-shaped titles, bad origins and forged senders. Verify rejection without logging input.
2. Deny or revoke site permission, navigate within a single-page app, close the tab, freeze the page, terminate the host and restart the worker. Verify immediate invalidation or disappearance within five seconds. Confirm an old command cannot reach a new track.
3. Verify YouTube and YouTube Music labels, colours and real play/pause. Test Spotify web and Apple Music web. Exercise two tabs and a desktop player, rapid previews, muted tabs, ads, pause expiry and fallback. Require one winner change per qualifying start.
4. Send media frames to the activity receiver and invalid activity frames to media. Confirm isolation. Keep a download and Reveal active through a media failure. Run every existing Chrome download and installer test with browser music disabled, denied and enabled.
