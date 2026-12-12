# Decisions

Product and technical decisions, newest first, with what they rule out. The behaviour itself is
in [spec.md](spec.md).

## 2026-12-10: Streamed dictation cleanup, speed defaults and shadow measurement (issue #166)

| Choice | Rejected | Why |
|---|---|---|
| Dictation cleanup is a streamed request; the answer is taken at `finish_reason` and the stream is still read to `[DONE]` (at most 5 s more) | Keep the one-piece request; stop reading at `</OUTPUT>` or at the finish | A streamed answer shows when the first token came, which is what the deadlines below need. Reading to the end keeps the HTTP/2 connection reusable and lets the usage chunk arrive; the paste does not wait for it. |
| The cleanup timeout limits silence, not the answer: one limit for the first token and the same limit between chunks, both the existing timeout value (10 s unless changed) | A cap on the whole response; new settings for the two limits | The 10 s cap cut off long dictations that were arriving steadily. Nothing that worked before fails sooner, and a long answer now takes as long as it needs. |
| The shared chat session's backstop on a whole request is one hour, up from five minutes; each request's own timeout is unchanged | Keep five minutes; a second session for streamed requests | URLSession applies that limit to a healthy stream too, so five minutes was still a cap on a long answer from a slow provider. A second session would not share the connections opened at recording start. |
| Only a `data:` line counts as activity | Count every byte | A gateway keeps a stuck request open with `: keep-alive` comments. Counting them would never time out. |
| One hedge: a second identical request when no first token has come within the measured delay (p95 of the last 20 first-token times for that host and model, times 1.25, at least 1 s; 2.5 s until there are 8). The first to produce a token is kept and the other cancelled | Hedge every request; a fixed delay; retry after a failure | A second request costs tokens, so it is sent only when the first is slower than this model normally is. An outright failure (an error status, a dropped connection) is not retried: the raw transcript is pasted at once, as before. |
| A partial answer is a failure: a stream that ends without a finish, or finishes with `length` or `content_filter`, pastes the raw transcript | Paste what arrived | Half a cleaned dictation reads as complete and silently loses the rest. |
| An endpoint that ignores `stream` and answers with one JSON body is still understood | Treat it as a failed stream | Local and custom OpenAI-compatible servers do this. Its error body and its `length` or `error` finish are handled the same way. Nothing was streamed, so it has no first-token time and does not feed the hedge delay. |
| With Reasoning on "Omit", the Dictation prompt asks for reasoning off (`effort: none`); a prompt's own reasoning setting and any explicit level are sent as chosen | Change the stored setting; apply it to every prompt | Thinking before a cleanup answer is the largest avoidable wait. "Omit" is what an untouched install has, so it is the only value read as "not chosen". Other prompts keep the provider default. |
| A model that refuses reasoning off (HTTP 400 naming the field) gets the request once more without it, and is remembered on this Mac (`llm.reasoningOff.rejectedModels`, 32 models) only after that second request worked | Fail the cleanup; remember on the first 400; forget at relaunch | Temperature already works this way, in memory. Remembering before the retry worked would blame the field for an unrelated 400, and forgetting at relaunch would cost every first dictation a round trip. |
| Routing "Auto" sorts by speed for dictation cleanup: `latency` up to 150 transcript words, `throughput` above. An explicit Latency or Throughput is sent as chosen, and Auto still sends no preference for everything else | One sort for every length; change the stored setting | A short answer is mostly time to first token, a long one mostly tokens per second. Other requests (commands, meeting notes, replies) were not measured and keep OpenRouter's own choice. |
| Default model and no `max_tokens` unchanged | Cap the output to bound time | A cap truncates a long dictation (issue #90), which is now a failure anyway. The limits on silence bound the wait instead. |
| Speculative cleanup is measured, not run: the live transcript at the stop, 150 ms later and at capture stop is compared, byte for byte after the same vocabulary corrections, with the final transcript, and three booleans are logged | Start the cleanup early now | Starting early only helps if the early transcript is the final one. The log answers that with no extra request and no text in it. Measured for Soniox and xAI streaming with cleanup on. |

## 2026-12-09: Post-recording latency, the changes that cannot alter output (issue #164)

| Choice | Rejected | Why |
|---|---|---|
| Read the selection and the focused field once, when recording starts, whatever the Screen Context setting; "read, found nothing" is final | Read after transcription when nothing was cached | A nil result was read again after the transcript arrived, and with Screen Context off every read happened there: an Accessibility round trip, or 600-900 ms for the copy fallback, between the transcript and the paste. |
| Copy fallback only when Accessibility cannot read the selection (unsupported attribute, no value, not implemented, cannot complete, failure) | Fall back whenever no text came back | "Nothing is selected" is an answer. A synthetic Command-C for it costs most of a second and borrows the clipboard. |
| A read of the selection is cancelled with its dictation and checks before it clears the clipboard, asks for a copy or retries; the old clipboard goes back only while the change count is the one its own clear or copy left | Let a read that started with a cancelled recording finish; restore whenever the count read just before matches | The read runs beside the recording now, so Escape can come while it is queued or waiting. It would then clear the clipboard and send Command-C to whatever app is in front, and a restore that re-reads the count overwrites a copy the user made meanwhile. |
| `SCScreenshotManager` image straight into Vision, with the stream capture's size and pixel format, `.accurate` | A stream started and stopped for one frame, encoded to PNG and decoded again; a smaller or faster read | The stream and the PNG round trip were pure overhead. Size and recognition level are unchanged, so the words found are the same. A failed screenshot falls back to one stream frame. |
| Store the quick local terms as soon as the screen is read; the Apple Intelligence terms replace them only if they are back before the transcript | Wait up to 500 ms for the refined terms, then use nothing | The wait usually ended with no terms at all. Quick terms now are worth more than refined terms too late. |
| Cancelling a capture cancels its Vision request and the model call | Let an abandoned capture finish in the background | An abandoned capture kept the neural engine busy while the next step needed it. |
| Reuse screen terms for the same window (process, window number, title, frame) for 15 s | Capture on every dictation; a longer or app-keyed cache | A second dictation into the same window moments later sees the same screen. Any change of window, title or place captures again, and only a capture that ran to the end is kept. |
| Warm the cleanup and upload connections with one unauthenticated `HEAD` per host at recording start and at the stop, at most once per 20 s | Send a real request early; keep-alive pings | Opens DNS, TCP and TLS without a key, a body or any cost at the provider, in a detached task that recording never waits for. |
| Keychain values cached in memory for 5 minutes, dropped on every save or delete | Read the Keychain for every request; cache forever | A request no longer pays a Keychain round trip, a change made in the app shows at once, and one made outside it within minutes. A missing key is never cached. |
| Capture-stopped callback runs alongside transcription and is waited for before the session ends | Await it before transcription; never wait for it | The main-actor hop no longer delays ASR, and `finish` still returns only after Escape has been disarmed. Its time is reported but is not a stop-to-paste stage, since it overlaps them. |
| Release tail woken by the 200 ms floor, the 600 ms cap or a new frame | A 10 ms poll | The tail ends when it may, with nothing added. The floor is the full remaining time slept, so it is never shorter (decision of 2026-12-08). |
| xAI and Parakeet live finalize while the silence gate reads the file; Soniox still waits for the gate | Overlap every streaming engine | Soniox reports stream errors to the user from inside its finalizer, and a clip the gate discards must never surface one. The other two only return text, which an abort throws away. |
| An xAI finalizer knows its stream and stops after any wait once that stream is no longer current; a silent clip still aborts without waiting for it | Wait for the finalizer before the session ends; trust that it ends with the abort | Started early, a finalizer can still be suspended when a silent clip aborts the stream, and resume after the next recording has begun one on the same provider. It then read that stream's state and closed it. Waiting for it would hold a silent dictation on the network. |
| Controller state is pushed on one ordered stream; what has no controller event (Beeper statuses, end of startup, the start grace period) re-applies the last state itself | Poll the controller; a 200 ms timer re-applying the last state | A stage shows the moment it starts, and "inserted" always precedes "Idle" because both travel on the same stream. The timer woke the app 5 times a second while idle (issue #170); the Beeper flags' `didSet`, the end of startup and one 1.5 s recheck cover the same cases. |
| Clipboard snapshot taken while recording, used only if `changeCount` is unchanged at the paste | Snapshot at the paste; a lighter snapshot | Reading a large clipboard took time between the transcript and the paste. The snapshot is the same complete one, and a clipboard that changed is read again. |
| Paste script compiled once on its own thread; a -1743 denial is remembered for 5 minutes | Compile per paste; a System Events no-op while recording to test the permission | Compiling was most of the script's cost. The permission is read with `AEDeterminePermissionToAutomateTarget` (never prompts); nothing is sent to System Events until the paste itself, so no consent prompt can appear mid-dictation. |
| Press Paste through the Edit menu, found by title on every paste | Search every menu; keep the menu element between pastes | The item is in Edit in practice, and a stored element goes stale when focus changes. The whole menu bar is still searched when Edit has no match. |
| Cap `<ACTIVE_TEXT_FIELD>` at 6,000 characters around the cursor and `<SELECTED_TEXT>` at 12,000 | Send whole documents; keep only the head | A long note or source file made the request slow for nothing. The text near the cursor is what the dictation continues, and the head rarely is. History keeps the full field. |
| System prompt, `<CONTEXT>`/`<INPUT>` order and `max_tokens` untouched | Trim or reorder now | They can change output, so they are judged against the golden set in Phase 2. |

## 2026-12-09: Stage timings and a golden set before any latency change (issue #162)

| Choice | Rejected | Why |
|---|---|---|
| Measure every stop-to-paste stage and log the remainder as `unaccountedMs` | Optimise the stages already suspected | The slow steps after transcription (context reads, the screen-context wait, the capture-stopped hop) were not timed at all; a remainder near zero proves the breakdown is complete. |
| One monotonic clock for every stage, injected into the controller | `Date()` for the model stage; real waits in tests | A wall-clock adjustment mid-request skewed `llmMs`. An injected clock lets a test script each stage and assert exact values. |
| Network timings on their own `[LLMNet]` line, from a per-task delegate | Fields on `[Timing]`; a session delegate | The chat client serves meetings and commands too, and a per-task delegate leaves the shared session and its requests as they were. |
| `[LLMNet]` names the gateway class, never the host or URL | Log the endpoint | A custom or local endpoint's address is the user's own. |
| `insert` returns the paste method | A second call to ask for it | The method is known exactly where the paste is issued, with no shared state. |
| A golden set of invented transcripts, checked by fixed rules, with a pinned fingerprint | Real dictations; an LLM judge | The repository is public, and a deterministic check gives the same verdict on every run and machine. Runs over different revisions of the set are not comparable, so a change must be deliberate. |
| The release tail, the missing `max_tokens` and the pipeline's order are untouched | Fold quick wins into this change | Measurement comes first so each later change can be judged against it. |

## 2026-12-09: Update indicator in the sidebar, scheduled checks without alerts (issue #152)

| Choice | Rejected | Why |
|---|---|---|
| Sparkle gentle reminders: scheduled checks never open Sparkle's alert; the sidebar capsule and the menu bar's "Install Update…" show the update | Let Sparkle show its alert when it judges the app in focus | The alert popped up over the user's work; the menu bar item keeps the update visible when the main window is closed. |
| The sidebar's check is a quiet background check with feedback in place | Sparkle's visible check window | A quick check should not open windows; "Check for Updates…" in the menu bar still uses Sparkle's window. |
| Offline scheduled checks show nothing; only a check the user started shows the warning | A persistent error icon | A laptop that is often offline would show a warning all day. |
| The update control shares the Settings row | A row of its own | The sidebar footer keeps its height. |

## 2026-12-09: Public MCP access with Tailscale Funnel (issue #39)

| Choice | Rejected | Why |
|---|---|---|
| Tailscale Funnel run by the app, server still on 127.0.0.1 | Binding another interface, or a tunnel of our own | Tailscale already terminates TLS on port 443 with a real certificate; the server never listens beyond loopback. |
| Static bearer token, sent by Claude.ai's "API key" sign-in as `Authorization: Bearer` | OAuth 2.1 with dynamic client registration in the app | The simplest option the major cloud connector accepts. An authorization server in a menu bar app is a large new attack surface; OAuth-only connectors (ChatGPT) wait for a follow-up. |
| Public requests identified by `Tailscale-Funnel-Request` | By `Host`, or treating everything as public while Funnel is on | Tailscale sets the header on Funnel traffic and strips client copies, so a public client cannot pass as local; tailnet and local agents keep the normal limits. |
| 403 for Funnel requests unless public access is on in the app | Trusting any Funnel that exists | A Funnel set up by hand, or left from an earlier session the app could not confirm, serves nothing until the user turns public access on here. |
| Foreground Funnel as a child of the app, under a `/bin/sh` watchdog | `tailscale funnel --bg` | A `--bg` route outlives the app: after a quit or crash another local account could bind the freed port and catch the connector's token (Codex security review). A foreground route ends with its process. A normal quit waits for it with the listener still bound; after a crash the watchdog ends it on a best-effort basis, seconds at most after the port is freed. |
| Persistent routes to the MCP port are removed, never trusted; no stored "public" setting | Showing a found route as on, or re-running Funnel at launch | Public access is never turned on except by the user in this session. |
| Doubling lockout for public failures, right token still passes | A lockout that blocks everyone | Funnel names are in certificate logs, so strangers will knock; a global hard lockout would let them shut out the real agent. |
| Access log in memory, known names only | A file log, or logging arguments | Nothing secret or user-written reaches disk or the UI; it resets on quit. |
| Only a route to the MCP port is removed | `tailscale funnel reset` | Never undoes the user's other Serve or Funnel set-ups. |

## 2026-12-08: Dictation start no longer waits for the speaker mute (issue #98)

| Choice | Rejected | Why |
|---|---|---|
| Send mute and unmute to a serial queue; recording starts at once | Mute, poll for it and sleep 100 ms before recording | The wait cost 100 to 250 ms at every start and up to 150 ms at every stop. |
| Keep the mute switch and unmute only what the app muted | A volume fade with readback checks | The app cannot tell its own volume writes from the user's by reading the level back; QA found the fade left volumes wrong in ordinary use. |
| Bluetooth LE skipped like classic Bluetooth | A wider headphone classifier | Smallest change that covers AirPods on LE; other routes behave as before. |
| A meeting that starts mid-dictation lifts the mute at once | Hold it until the dictation ends | The meeting records system audio. |
| Start chime keeps its old order (plays as recording starts, after the mute request) | Chime first, mute after it | Muting after a ~130 ms chime would let music into the opening words; the chime was already muted this way before. |
| Unmute on quit (500 ms cap) | Nothing at quit | Quitting mid-dictation must not leave the output muted. |

## 2026-12-08: Spoken commands without cleanup, opt-in (issue #95)

| Choice | Rejected | Why |
|---|---|---|
| Three commands, only with cleanup off and the setting on (default off) | Keep commands LLM-only (decision of 2026-11-04) | Cleanup off is the fast, private, offline mode; raw output stays verbatim by default. |
| A command counts only as a whole sentence ("New line.", "Scratch that.") | Mid-sentence spoken punctuation with literal-use guards | Tested phrases such as "Use comma as the separator", "period cramps" and "scratch that area" kept breaking; the transcribers already punctuate. |
| "Scratch that." removes nothing when the sentence's start is uncertain | Guess the boundary | Removing too much is worse than leaving a sentence. |
| No continuation casing and no caret read | Lower-case after mid-sentence text read through Accessibility | It lowered names after "and", broke non-English spacing and put Accessibility waits on the paste path. |

## 2026-12-08: Disk-space check before local model downloads (issue #96)

| Choice | Rejected | Why |
|---|---|---|
| Refuse a download unless twice the largest model (1 GB) plus 32 MB is free, read as capacity for important usage | Per-model sizes | Every local model is 0.56 to 1 GB; one figure needs no upkeep. |
| Unknown capacity never blocks | Fail closed | A volume that cannot report space should not lose model downloads. |
| No HTML sniffing, retry, staging or progress throttle of our own | Build them in the app | FluidAudio 0.18.5 already retries dropped connections, rejects HTML bodies, checks published sizes and moves each file into place; Qwen checks its safetensors headers; progress already skips sub-1% changes; files are replaced only after a load failure. |

## 2026-12-08: Meeting and Compare pages (issue #80)

| Choice | Rejected | Why |
|---|---|---|
| Meetings is a Timeline filter; a meeting opens in place of the list with a Back link | Keep the list beside the detail | One way to browse everything; the reading column needs the width. |
| Back names where it returns ("Meetings" or the day) and is ⌘[ | A generic "Back" | Says where you are going, as in the Paper frames. |
| Resume Recording and Retry Discard move into the meeting menu; Export stays filled | Keep them as labelled buttons | The approved header has one filled action and a menu. |
| The recording and error status moves above the Meetings page | Keep it in the removed list | It still shows where meetings live, and start failures also alert from the header. |
| Compare from an entry shows what it was ("9:41 am dictation in Mail") and Back | A bare page | It says which recording is being compared and how to return. |
| The Timeline stays mounted, hidden, under a meeting or Compare opened from it | Save and restore its scroll and open card | Back returns to the same place, open card and search with no restore code; the list was already in memory. |
| Search hides on those pages (⌘F does nothing) and keeps its query for Back | Search the meeting | The meeting page has nothing the Timeline search applies to. |
| A stopped meeting's row reads "Finishing…" with a small spinner until it is saved | Duration until done | Otherwise a meeting still being transcribed looks finished. |
| In notes, only one to six hashes and a space make a heading | Any leading hash | "#follow-up" and "#129" are text people write. |

## 2026-12-08: Main window shell (issue #80)

| Choice | Rejected | Why |
|---|---|---|
| A Timeline of dictations, commands and meetings by day replaces History; the sidebar filters it (All, Dictations, Commands, Meetings) | Separate History and Meetings lists | The owner approved the Timeline home; one place shows what happened today. |
| An entry is a command when its saved `promptID` is the Command prompt's; entries without one are dictations | Guess from the output or the LLM messages | Exact for new entries, and old files decode unchanged. |
| A header drawn in the page under a hidden title bar | Toolbar items | Toolbar items draw a band and their own bezels; the approved header has neither. |
| Compare Models moves to the header's More menu | Keep them in the sidebar | The sidebar holds only the Timeline filters and the pages that set up each mode. |
| Meetings stays the existing list and detail until the meeting page is redrawn | Redraw it now | Keeps this change to the shell; the meeting page follows separately. |
| Render tests draw borderless windows far off every display | Titled windows placed off screen | AppKit moved titled windows back on screen during the run. |
| Loading a History page never deletes: a page fills the list only to the limit, and only a new entry applies retention on disk | Trim to the limit after every load | An entry saved while a page was being read could make that load delete an older saved entry and its audio. |
| Entry menus offer Delete (with the meeting page's confirmation), and Compare Models only for this Mac's entries | Compare for synced entries | Synced entries are read-only, like Reprocess: they are never sent to a model from another Mac. |

## 2026-12-08: Dark neutral theme (issue #80)

| Choice | Rejected | Why |
|---|---|---|
| Fixed surface colours per appearance (dark: black sidebar, #0A0A0B window, #121214 cards, #1F1F22 hairlines; light: the neutral light values) | System window and fill colours | The owner chose the darkest of the drawn levels; system colours are grey, not black. Light appearance stays and follows the same rule. |
| Lists keep native selection (click, arrow keys, VoiceOver) and stop drawing the highlight, and rows draw a lighter tone of their surface | Accent highlight; rows as buttons with no list selection | The accent highlight is blue and its white text is unreadable on a light tone; buttons would lose keyboard selection. |
| Switches keep the system accent; checkboxes, progress and links take a neutral tint, filled actions use `PrimaryButtonStyle` | A neutral app accent colour | A neutral accent would also grey the switches, and the accent-filled default button puts white text on it. |
| Focus rings, text selection and native menus keep the system accent | Override them | They are drawn by AppKit from the user's system accent; overriding them means replacing native controls. |
| Floating panels keep system fills (`panelCardFill`, `panelSeparator`) | The window card colours | They sit on material over other apps, not on the window background. |

## 2026-12-08: Detected meetings record the call app's microphone (issue #97)

| Choice | Rejected | Why |
|---|---|---|
| On System default, a detected meeting records from the input the call app is using (`kAudioProcessPropertyDevices`) | Always the system default | Me should be the voice the call hears, for example AirPods picked inside Zoom. |
| A microphone the user chose always wins | Call app first in every case | An explicit choice is respected; no new setting. |
| Manual meetings unchanged | Guess which app is the call | Without a detected app there is no reliable call process to ask. |
| If the call app's microphone fails to start, that run is ended and the meeting starts once on System default, with no gain change; a later stream restart looks the call app's microphone up again; a user stop or permission error never falls back | Leave the failed attempt running; raise the gain of a device the user did not pick | Only the stream that recorded counts, and a fallback should not touch an input's volume. |

## 2026-12-08: Retire the Codex and Hermes integrations (issue #120)

| Choice | Rejected | Why |
|---|---|---|
| Remove the Codex integration (and Hermes after it); keep Beeper | Keep them behind the Experimental badge | Not used, and both depend on third-party apps whose local interfaces keep changing. The app should be as light as possible. |
| Leave the retired features' UserDefaults keys, files and Keychain items on disk, unread | Delete them on upgrade | Deleting user data is irreversible and buys nothing; an older build or a downgrade still finds them. |
| Settings sync lists the retired keys as excluded | Keep syncing them, or strip them from the file | The merger keeps entries it does not sync, so older builds on other Macs still read their values. |
| Keep the shared floating response window and its `Hermes*` type names for Beeper | Rename it in the same change | Renaming is churn across many files and conflicts with the main-window rebuild; it can follow on its own. |

## 2026-12-08: Meeting microphone stream restarts instead of ending the meeting (issue #97)

| Choice | Rejected | Why |
|---|---|---|
| Restart only the ScreenCaptureKit stream on a stop that is not the user's or a permission's, 5 tries over about 9 s | Stop the meeting on any stream error | Device and route changes can end the stream while the meeting goes on; the tap, writers and timeline keep running. |
| The restart budget resets only when the installed stream delivers a microphone buffer | Reset after a successful start, or after some uptime | A stream that starts but never delivers cannot renew its own budget. |
| One `MeetingStreamRun` per meeting owns its stream, replacement, recovery task, stall timer and failure count behind a four-case state (running, recovering, starting, ended); start creates it, stop ends it, and an ended run ignores everything | A run token plus loose fields on the service; per-case flags | Loose fields let one run corrupt itself (a user stop that still restarted, a failed stream that kept counting, stop skipping the files); a state the run owns makes those impossible. |
| A microphone stall (6 s without buffers) is recovered like a stream error, and running out of attempts ends the meeting with what was recorded saved | No stall check, or retry forever | Buffers flow even in silence or mute, so five failed restarts mean the microphone is not recording; saying so beats recording nothing. |

## 2026-12-08: Keep microphone warm, opt-in (issue #112)

| Choice | Rejected | Why |
|---|---|---|
| Opt-in, off by default: after a dictation keep the same engine and microphone running for 30 s, 2 or 5 minutes, with a tap that drops every buffer | Nothing open between dictations, always; keep it open from launch | A Bluetooth headset switches to call mode each time its microphone opens, which delays the start. Keeping the input running is the only thing that skips the switch; holding the device without running it does nothing. Off keeps the light default. |
| Reuse only when the next dictation resolves to the same microphone, bound the same way, with the engine still running; a fresh file, tap, first-audio gate and session every time | Reuse whatever is open; keep the old writer | The warm path differs from a cold start only in start time. Any mismatch or failure releases it and starts cold. |
| Any microphone, not only Bluetooth; the settings subtitle names the costs (microphone indicator on, headset music in call quality) | Bluetooth only; automatic caps when media plays | The owner picks the time; a wired mic gains little but nothing breaks. |
| Release when the time runs out, measured from the moment capture turns warm and checked again at reuse (an expired hold always starts cold), or on sleep, display sleep, screen lock, user switch, any display change (covers a lid closed onto an external display), a route change, a meeting starting, a microphone setting change and quit | Release on the timer only | An open microphone should never outlive the reason for it. Releases run on the thread that triggers them, never behind the recording's file close. The deadline counts from just before the tap swap; a release event during the swap cancels the hold. A warm start opens its file first and only then takes the hold and swaps the tap in one short step, so an expiry during preparation wins and the start goes cold. The setting is read at the hold itself, and a meeting's start releases the microphone before it opens it and blocks new holds until it ends. With the setting Off nothing of this is built. A legacy-recorder flag set outside the app is caught at the next start; a route change that keeps the engine's format and a screen saver that neither locks nor sleeps the display wait for the timer. |

## 2026-12-08: Meeting call audio survives output changes (issue #97)

| Choice | Rejected | Why |
|---|---|---|
| Rebuild the system audio tap after a default-output change or wake, stopping the old tap first | An overlapping in-place swap | Stop-then-start cannot duplicate audio; the short gap is padded in the saved file and stays visible in transcript times. |
| Event triggers only | A callback or digital-silence watchdog | Telling a broken tap from a quiet call needs output-activity probes that only real hardware can validate; churn during silence would cost gaps and CPU. |
| Keep the IOProc as is | A lock-free ring buffer rewrite | No observed defect; any glitch would touch only our own capture. |
| Three retries, then a warning in the meeting overlay and status | Stop the meeting, or fall back to ScreenCaptureKit audio | The microphone keeps recording; a later output change or wake tries again. |

## 2026-12-08: Local server LLM cleanup (issue #94)

| Choice | Rejected | Why |
|---|---|---|
| A local Ollama or LM Studio server, reached through its OpenAI-compatible API; its models are favorites with a `local:` prefix | Run a model inside the app with MLX | Nothing resident in the app and no new linked dependency. A built-in model needs MLXLLM compiled in, roughly 500 lines, about 1 GB resident for a 1.5B model, and small models over-edit the cleanup prompt. |
| No key, no app headers and no OpenRouter `provider`/`reasoning` fields to the local server | Reuse the gateway request as is | A local server needs none of them, and a key must never go to a host the user typed. |
| Plain http only to localhost, 127.0.0.1 or ::1; any other host must be https and typed by the user | Allow LAN http | A cleanup request carries the transcript and screen context. |
| The base URL stays on each Mac; local favorites sync like every added model; selection is per Mac (#83) | Sync the URL | A host and port belong to one Mac. A synced local favorite selected on a Mac without the server only falls back to the raw transcript. |
| No built-in on-device model for now (owner's decision) | Build MLX cleanup next | It would link the large MLXLLM library and hold about 1 GB while in use, against the lightness goal; the local server route covers the need. |
| The existing cleanup timeout and raw-transcript fallback, with a readable "not running" or "did not answer" error | A separate local timeout or a reachability probe before each dictation | A refused connection fails at once; a probe would add a request to every dictation. |

## 2026-12-08: Local live streaming dictation (issue #93)

| Choice | Rejected | Why |
|---|---|---|
| Parakeet Unified Live: FluidAudio `StreamingUnifiedAsrManager`, 2.08 s tier (`70_13_13` int8), as a Parakeet model choice | Parakeet EOU 120M (160 ms), Nemotron streaming (English, 560 ms and up), the 1.12 s or 0.32 s Unified tiers | Same weights and punctuation as Unified; decoder, joint and vocab are shared, and meetings already download this encoder. Measured on synthetic speech: same text as batch Unified on 42 s and 5 s clips, first live text about 2 s in, about 2% of one core while recording. The 1.12 s tier came in only 0.4 s sooner, with a 591 MB extra download. |
| A model in the existing Parakeet picker (download, status row, Retry) | A separate "live preview" toggle | No new setting: choosing the model is the opt-in. Batch Bark Clean stays the default. |
| Only the streaming model loads while it is selected | Keep batch Unified loaded for a final batch pass | Each Unified encoder holds about 580 MB of Neural Engine memory. The stream matched batch, so a batch pass would double memory for no measured gain. |
| The empty-stream fallback runs the backup recording through the same streaming model | Fall back to batch Unified | One model in memory; the stream over a whole file is the same decode. |
| A load failure keeps the files; Retry loads them again | FluidAudio's purge-and-refetch loader | Same rule as Cohere Nano: never delete a model automatically. |
| No vocabulary boosting yet | Boost the stream | Boosting a stream is configured per manager and cannot be turned off without reloading it; left out to keep this small. |
| While a dictation that started a live session runs (until its final text, WAV fallback included), a model change loads nothing, now or later; History Reprocess is off while any dictation records or finalises | Defer the load and run it after the session | One decoder at a time, with no queued work to race the fallback; the new model loads on next use like any cold model. |
| No prewarm decode | Prewarm like the batch models | The first chunk decodes while the user is still speaking, so there is no cold decode to hide. |
| A live session started with the recording owns that dictation: a stop-time selected-text voice override changes neither the provider nor the settings used for the result or the WAV fallback | Let the override pick another model at stop | The stream has already heard the whole recording; switching at stop would load a second model for a worse or slower result. |

## 2026-12-08: History and meetings sync one way (issue #83)

| Choice | Rejected | Why |
|---|---|---|
| Each Mac publishes its own history entries and meetings into its own folder (`iCloud Drive/WonderWhisper/Records/<folder id>/`) and only reads the others' | One shared library every Mac edits (#84, #108) | A single writer per folder means no merge can overwrite or drop another Mac's records. #84 lost records on a first enable with different history limits; #108 is superseded. |
| Other Macs' records are a cache kept apart from own records, never saved into History or Meetings and never counted by retention | Copy imported records into the local library | Retention and cleanup can only ever act on this Mac's own records, so a small limit on one Mac can't remove anything from another. |
| A user's delete on any Mac (own or imported) writes a tombstone into that Mac's folder, journaled and flushed before anything is removed; tombstones are never removed and delete always wins; the owner moves its copy and audio to the Bin | Deletes stay local; or the owner unlinks | Deleting a dictation on one Mac and seeing it reappear from another is the worst outcome. The Bin keeps an accidental delete recoverable. Tombstones come only from an explicit delete, never from retention or a missing file. |
| Imported meetings are read-only (no edits, resume, exports or webhooks); delete still works | Edit another Mac's meeting | An edit would need a second writer for the owner's file, which is exactly what the one-way design removes. |
| History has no delete action yet, so history tombstones only come from a future delete action; meetings already have one | Add history delete in this change | Keeps this change to the sync itself. |
| Turning the switch off removes imported copies from this Mac (they are a cache and rebuild on the next enable); own records are never touched; deletes made while off stay on this Mac | Keep stale copies while off | A Mac with sync off shouldn't keep showing another Mac's records that may since have been deleted. |
| The folder id is random and stored with the Mac's hardware UUID; a Migration Assistant clone mints its own | Use the computer name or copy the id | Two Macs writing one folder would break the single-writer rule. |
| A file that isn't downloaded or can't be read keeps its cached copy; only a readable listing without it drops a record. Envelopes carry `schema`; a newer schema is ignored and never rewritten | Treat unreadable as deleted | An evicted or half-synced file must never look like a delete. |
| Text and metadata only | Sync audio and screenshots | Size and privacy; recordings stay on the Mac that made them. |

## 2026-12-08: Model selection stays on each Mac (issue #83)

| Choice | Rejected | Why |
|---|---|---|
| Sync added models, prompt templates and the prompts in use, but not which model is selected | Sync the selection too, as before | On-device models are downloaded per Mac and a Mac may want a lighter model; the owner asked for the models and prompts, not the choice. A Mac keeps whatever selection it has at upgrade. Entries an older build already wrote to `settings.json` are left untouched, so older builds keep syncing them among themselves. |

## 2026-12-08: Cleanup guardrails (issue #90)

| Choice | Rejected | Why |
|---|---|---|
| Keep the raw `<INPUT><TRANSCRIPT>` envelope | JSON-escape the transcript | Every request, and so every existing prompt's results, would change; custom footers describe the raw form. |
| No `max_tokens` on cleanup | A cap of about 1.15× the input | Reasoning tokens count against it on OpenRouter, list formatting runs longer than the input, and prompts that expand text would be cut silently. |
| One do-not-answer line and a question example in the default dictation footer; an unedited saved default upgrades once, an edited footer never | A new rule for every prompt | Only users on the default prompt change; anyone who edited the footer keeps exactly what they wrote. |
| In dictation cleanup only, strip leading think blocks under one closed rule: the sent text has no think tag, the answer starts with one or more `<think>…</think>` blocks containing no "<", and what follows is non-empty with no think tag | Parse tags case by case, or strip for every caller | Case-by-case parsing kept missing shapes; one check either holds or leaves the answer untouched. Command, meeting notes and Ask can legitimately show a think block, and text the user dictated is never removed. |

## 2026-12-08: Adaptive release tail (issue #91)

| Choice | Rejected | Why |
|---|---|---|
| Never shorter than 200 ms, compared in whole nanoseconds rounded down | Finish early after quiet around the release; a float comparison with slack | A user who resumes after a pause would lose the start of the word the fixed tail keeps. |
| Keep recording past 200 ms while speech is still running (5+ speech frames, gaps up to 40 ms), until the last 160 ms of audio time is covered by quiet frames with strictly increasing timestamps no more than 25 ms apart, or 600 ms | A fixed 200 ms; counting quiet frames | A user who releases mid-word lost the end of it. Equal, backwards or overlapping timestamps proved 20 ms of quiet as 160 ms, so they never count. |
| Noise floor = the clip's quietest frame with signal, a dead band between quiet (floor + 6) and speech (floor + 10) | A percentile floor, one threshold | A percentile rose onto a soft trailing "s" in tests and would have cut it; the minimum only errs towards keeping audio. |
| Frames stamped with the tap's host time; the tail is measured from when the stop reaches the controller | Arrival time, the physical key-up | Arrival is a tap late; measuring from the stop keeps the standard path never shorter than before, even behind a chord guard. |
| Fixed 200 ms on the legacy fallback, a custom tail, or without frame levels | Adapt everywhere | Unchanged behaviour wherever the rule has no data. |

## 2026-12-08: Quiet-speech silence rescue and digital-silence notice (issue #91)

| Choice | Rejected | Why |
|---|---|---|
| Below -50 dBFS, still transcribe when 12+ windows (180 ms) run at `max(-66, noise floor + 12)` dBFS, one quiet window bridged | Lower the fixed threshold | Soft speech on a low-gain mic in a quiet room sits at -51 to -60 dBFS; a lower fixed line would let room noise through on louder mics. The contrast and length rules keep clicks and hum out. |
| Tell the user when a clip of 0.4 s or more is exact zeros | Drop it silently like any silent clip | A real mic always carries noise; exact zeros mean the mic sent nothing (muted, lid closed, stuck), and the user would otherwise retry into the same dead mic. |
| No sample-rate renegotiation on digital silence | Switch the device's nominal rate and back to unstick it | It changes a system-wide device setting under any call or app using that mic, and its benefit is unproven now that each dictation opens a fresh engine. |

## 2026-12-08: Start chime waits for real audio (issue #91)

| Choice | Rejected | Why |
|---|---|---|
| Play the start chime when the mic delivers its first buffer; a Bluetooth headset's first buffer at -70 dBFS or louder, capped at 2.5 s | Chime the moment recording is requested | A headset streams silence while it switches to call mode; a chime before that invites the user to talk into nothing. |
| Recording starts exactly as before; only the chime moves | Hold the recording until the mic is live | Holding would lose audio and add latency; the backup WAV already captures everything. |
| No late chime after a cancel or stop | Play it anyway | A chime after the user gave up is noise. |
| Leave the chime player as is | Rework `SoundFeedback` (long-lived engine, idle release, output route listeners) | It works today; a rework is a separate change with its own risk. |
| Legacy capture fallback chimes at start as before | Gate it too | The fallback is the old behaviour on purpose. |

## 2026-12-08: Bluetooth and closed-lid microphone routing (issue #91)

| Choice | Rejected | Why |
|---|---|---|
| Following the system default, dictation passes over a Bluetooth headset for the built-in or a wired mic | Record from the headset | Opening a headset's mic switches it to low-quality call audio, cutting music to mono for the length of the dictation. |
| No Settings toggle; choosing the headset in Preferred order is the way to use it | A "Use Mac microphone instead of Bluetooth" switch | Same outcome with no new setting; an explicit choice always wins. |
| A closed lid skips the built-in mic, explicit or default; when it is the only real input the start fails as an unavailable mic | Record from it anyway | A MacBook disconnects its mic with the lid closed, so it records silence. |
| A stand-in that fails to open fails the start; only a mic the user chose falls back, by the same rules | Retry on the system default | The default may be the headset or closed-lid mic the rules passed over. Gain is only raised on the mic actually opened. |
| Virtual and Continuity inputs never stand in | Treat them like wired mics | They are often aggregates or a phone that is not at hand. |
| Route at each dictation start (and when Settings opens) | IOKit lid and Core Audio device listeners | Each dictation already resolves its mic; listeners would only refresh an open Settings pane. |
| Only the device-bound capture path routes | Route the legacy fallback too | The fallback is the old behaviour, unchanged on purpose. |

## 2026-12-08: Device-bound dictation capture (issue #91)

| Choice | Rejected | Why |
|---|---|---|
| One `AVAudioEngine` per dictation, bound to the chosen mic through `kAudioOutputUnitProperty_CurrentDevice` | Keep `AVAudioRecorder` and switch the macOS default input | Switching the default took up to 1 s at start and again at stop, and moved every other app's microphone. |
| One tap feeds the backup WAV, the streaming sink and the meter | `AVAudioRecorder` plus a second engine for Soniox/xAI | Two input streams on one device for streaming engines; one pass is lighter and keeps file and stream identical. |
| Backup WAV written incrementally on the audio queue | Keep samples in memory and hand them to the silence gate and local models | Real timing logs show audio prep at 0-1 ms; a memory path would add a second API to every engine for no measurable gain. |
| `AVAudioEngine` on the input unit | A raw Core Audio HAL IOProc stack | The HAL route needs its own format, ring-buffer and route recovery code; the engine already handles them. |
| Route change mid-recording: restart the tap on the new format (at most 3 times, older taps' buffers dropped); if that fails, end the dictation and keep what was recorded | Stop on any change; or leave the dictation running with no input | Opening a Bluetooth mic can change its format right after start; stopping would end those dictations, and a silent running dictation hides the failure. |
| Stop is one sequence on the audio queue; the stream is detached only after the file is closed | Detach the stream, then stop the file | A buffer queued between the two steps reached the file but not the stream. |
| Hidden `audio.capture.legacyRecorder` fallback for one release | A Settings row, or no fallback | Real hardware varies; this gives a way back without adding UI. |
| Multichannel input: one channel per session (channel 1, or the louder one in the first buffer with signal, then locked), after `AVAudioConverter` normalises any layout to planar Float32; the file, stream, meter and gates all use it | The converter's downmix; averaging the channels that carry signal | The downmix wrote silence for discrete layouts; averaging cancelled opposite-polarity channels and stepped in level when a channel woke up. |

## 2026-12-08: Cohere Transcribe 2 Nano on device (issue #82)

| Choice | Rejected | Why |
|---|---|---|
| Nano through FluidAudio's `CoherePipeline` (Core ML, Neural Engine) | A GGUF runtime (CrispASR), an MLX port, or Python `mlx-audio` | A library route in the package that already runs Parakeet: no second native runtime, no port. Measured on an M4 Pro: about 150 ms per 5 s utterance warm and a 515 MB download. In the app process it adds about 650 MB of footprint while loaded, which the idle unload gives back. |
| FluidAudio pinned to revision `5ce73147` (main, 7 Dec 2026) | Wait for a tagged release | Cohere support is merged but not released. **This pin is a revision on an unreleased Beta: move it to the first tagged FluidAudio release that contains `CoherePipeline` with `.transcribe2Nano`.** The other upstream changes since 0.18.5 are TTS work and a Phonon-2.5-only encoder placement change the app does not use; the Parakeet benchmark is unchanged. |
| No full 2B model on device | Offer Transcribe 2 (2B) locally | FP16 only (INT8 breaks it): about 4 GB to download and 4.2 GB resident, against the app's lightness goal. The 2B model stays a cloud engine. |
| Same idle unload as Parakeet ("Keep model in memory", busy check, key-down reload) | Keep Nano resident while selected | It must not sit in memory unused; reusing the existing setting adds no new preference. |
| Verbatim transcript mode | `clean` | Matches what the other engines return; cleanup is the LLM step's job. |
| Download from Settings; a dictation with no model fails with a clear message | Download on the first dictation | A 515 MB download inside a dictation would stall it for minutes. |

## 2026-12-07: Ask tab in the live meeting window (issue #33)

| Choice | Rejected | Why |
|---|---|---|
| Retrieval step: search the vault per question and send the best excerpts | Give the model search/read tools | The app's AI client has no tool-call support; adding it would mean a tool loop on two gateways for one feature. Retrieval is one bounded request whose vault reads are fully under the app's control. |
| Long meetings: recent turns verbatim, earlier turns condensed and evenly sampled, all local | Summarise the earlier part with an extra model call | No added latency or failure point, deterministic and testable; the recent part, where most live questions point, stays exact. |
| Meeting-notes model and key | A new Ask model setting | No new setting or key; the notes model is already chosen for meeting content. |
| A separate `MeetingAskController` | Chat state on `MeetingCoordinator` | Streaming text would republish the coordinator and redraw the transcript per token. |
| Save finished turns in `MeetingSession.askTurns` | Keep the chat in memory only | One optional field decoded with a default is cheap and backwards compatible; a resumed meeting keeps its chat. |
| Confine reads by real path (`realpath`) | Prefix checks on the joined path | Catches `..`, absolute paths and symlinked files and folders that point outside the vault. |
| "Search my Obsidian notes" remembered per Mac, not synced | Per meeting, or synced | A privacy choice tied to a per-Mac folder; a user who turns it off expects it to stay off. |
| Ask is the second tab | Last tab | The issue asks for it beside the transcript. |
| An answer stream is complete only on `[DONE]` or a `finish_reason`; a close before either is an error with Retry | Treat any clean close as done | A gateway that drops mid-answer would otherwise save a truncated answer as if it were whole. `finish_reason` still counts so providers that close without `[DONE]` keep working. |
| Cite notes by vault path; a title counts only when one sent note has it | Cite by title | Two notes can share a filename in different folders; a path never guesses. |

## 2026-12-07: Interface redesign on one design system (issue #54)

| Choice | Rejected | Why |
|---|---|---|
| Settings as a sidebar of pages | Keep 8 toolbar tabs | 8 tabs barely fit at 680 pt and collapse to an overflow chevron; a sidebar scales, and it is the layout the reference pointed at. |
| Keep the grouped `Form` as the settings card | Custom card views | The system form already gives native cards, keyboard navigation, VoiceOver and Increase Contrast; the components only enforce the text budget on top. |
| Long help in an info popover | Footers and two-line subtitles | Most of the text on a page was help few people read twice; one click away keeps it without the noise. |
| Notes / Transcript switch only for finished meetings with notes | A switch on live meetings too | Live transcript following (#37) stays exactly as it was. |
| Rendered evidence (offscreen, composited when capture is already allowed) | Hands-on QA windows during the day | Opening Settings brings a window forward over the user's work; renders show the real views at real sizes in both appearances. |
| Keep `Radius.panel` (16) for floating windows | Fold it into `card` (10) | The overlays sit beside system windows, whose corners are larger than a card's; 10 pt looked boxy next to them. |
| Live meeting header on two rows only when the title would be cut | Always two rows, or truncate the title | One row keeps the panel short at the default size; the second row appears only when the meeting name would not fit beside the controls. |

## 2026-12-07: Read-only MCP server for meetings (issue #38)

| Choice | Rejected | Why |
|---|---|---|
| Own minimal Streamable HTTP server on Network.framework | The official Swift SDK (`modelcontextprotocol/swift-sdk` 0.12.1) | The SDK's HTTP server transports need a separate HTTP server (its example uses SwiftNIO) and bring swift-log, swift-system and eventsource. Three read-only tools with JSON replies need little JSON-RPC; fewer dependencies and less surface. |
| Dual-era: `2026-07-28` stateless plus the `initialize` handshake of `2025-03-26` to `2025-11-25` | Only the newest version | Most agents still speak the handshake versions; supporting both on one stateless endpoint costs little. |
| JSON replies only, no sessions, one request per connection | SSE streams, `Mcp-Session-Id`, keep-alive | Nothing to stream and nothing server-initiated; less state for a hostile client to hold. |
| Bind 127.0.0.1, remote access via Tailscale Serve outside the app | Listening on all interfaces, or running `tailscale` from the app | The app never exposes itself on the network; the user controls the tailnet set-up. |
| One bearer token, behind an `MCPAuthenticating` protocol | OAuth, several tokens | Simple to set up now; another scheme can be added later without touching the server. |
| Failed-auth limit is global and the right token passes during it | Per-client limit, or blocking everyone | Behind Tailscale Serve every request comes from 127.0.0.1; a bad client must not lock out the real agent, and the 256-bit token cannot be guessed. |
| Read meeting files directly and read-only | `MeetingSessionStore.loadAll()` | `loadAll()` rewrites the manifest of a meeting still recording as interrupted. |
| Fixed default port 7373, user-editable, failure shown | Picking a free port | Agents are configured with a URL; a silent port change breaks them. |

## 2026-12-07: Latest transcription models (issue #32)

| Choice | Rejected | Why |
|---|---|---|
| OpenRouter Voice default `openai/gpt-transcribe`, retired ids mapped to it | Keep `gpt-4o-mini-transcribe` until shutdown | OpenAI shuts the GPT-4o transcribe family and Whisper 1 down on 26 Feb 2027 and names `gpt-transcribe` as the replacement. Faster in our smoke test (1.1 s vs 1.8 s); about 1.5x the per-minute price. |
| Map retired ids at load and at request time | Load-time only | Prompt overrides and synced settings can still carry an old id. Settings' model field and the menu bar's custom ID prompt take free text, so bare ids such as `whisper-1` are mapped too. |
| Groq, xAI and Soniox unchanged | Pin xAI's model id in dictation | All already on the provider's latest; xAI dictation omits `model`, which means its best model. |
| FluidAudio 0.18.5 | Stay on 0.18.0 | Decoding and vocabulary fixes for the models we ship; no API change and no file-set change, so no re-download. |
| Add Nemotron Unified as an opt-in model | Phonon-2, Phonon-2.5, Parakeet Redux, Bark 3.0 verbatim, Nemotron 3.5 Transcribe Lite, Cohere, SenseVoice, LFM3-Audio | Nemotron Unified is the only candidate that is clearly better at something (punctuated multilingual dictation on the Unified pipeline). The others are near-duplicates of Ultra or Unified, less accurate for dictation, or need a new pipeline. |
| Nemotron in automatic language mode | Feed the app language as its prompt | Automatic mode transcribed en/de/fr/es correctly; a fixed prompt would need a reload per language change. |
| Default stays Bark Clean | Make Nemotron the default | Bark Clean is better for English dictation; Nemotron wins only off English. |

## 2026-11-04: Soniox STT v6 for dictation and meetings (issue #23)

| Choice | Rejected | Why |
|---|---|---|
| Switch to v6 now | Wait for the 15 Dec 2026 auto-route | We see the format changes in testing rather than in users' dictation. |
| Spoken commands applied by the cleanup rules | A local parser on the transcript | Telling a command from a literal word ("trial period") needs context; a parser would misfire. |
| Raw output stays verbatim | Applying commands without cleanup | Raw mode promises the words as heard. |
| Upgrade only exact previous defaults | Overwrite all saved rules, or never upgrade | Keeps every customisation while unedited installs get the new rule. |
| Auth header fix in this issue | A separate issue | Same file and the same live sessions to test; deadline 15 Jan 2027. |
| Key in the header only, no `api_key` in the start message | Send both during the transition | A live v6 session confirmed the header alone authenticates, and a wrong header key is refused. |
| Agent features unused | Turning on agent text input | They need the agent's own reply text, which dictation and meetings do not have. |
| Recovery terms rebuilt at recovery time from the session's names | Persist the live terms with the session | Same builder policy as the live streams without a new stored field; names, the main win, come from the session either way. |

## 2026-11-03: Meeting webhooks for MausBot automations (issue #20)

| Choice | Rejected | Why |
|---|---|---|
| Add `Idempotency-Key` and `X-Webhook-Event` alongside the existing headers | Rename the `X-WonderWhisper-*` headers | Existing receivers and signature checks keep working. |
| One delivery id string in body and headers | Leave header and body casing different | A receiver comparing them, or a bot reading MausBot's "Delivery ID", sees one value. |
| Move a pasted secret into a Keychain header | Keep it in the URL | URLs sit in plain preferences; header values stay in Keychain. (Endpoints are already left out of settings sync.) |
| Don't migrate saved endpoints | Migrate on load | A saved secret-in-URL address works; migration adds a Keychain write that could lose a working secret, for no gain. |
| MausBot defaults 40,000 bytes / 30 s / 30 s plus a formatted-length guard | Today's 3,800 / 7 s / 30 s, or no split | Few runs per note; 30 s apart usually stays under 3 unfinished runs (retries cover the rest); the guard catches notes where bytes alone would still be cut. |
| `ignored` and `captured` are delivered with a status, no retry | Treat as failure and retry | A retry gets the same answer; the fix is on the receiver. |
| Read at most 4 KB of a 2xx body, never store it | Ignore bodies, as today | Needed to tell these outcomes apart; the cap and no storage keep it safe. |
| Ship a receiver helper and `part.sha256` now | Leave assembly to each receiver after release | A run only sees its own part; without durable assembly a long note arrives as unrelated fragments. The checksum lets the helper prove the bot copied each part exactly. |
| An unsplit send to a MausBot address that would be cut fails with "turn on Split" | Split it anyway | Splitting changes the payload shape the user chose to turn off; failing is honest and the fix is one toggle. |
| Take the status as soon as the response headers arrive (per-task `URLSession` delegate) | `URLSession.bytes(for:)` | A connection that drops after a 2xx status must still count as delivered; the async bytes call can throw before handing back the status. |
