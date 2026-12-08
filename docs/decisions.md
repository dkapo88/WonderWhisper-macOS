# Decisions

Product and technical decisions, newest first, with what they rule out. The behaviour itself is
in [spec.md](spec.md).

## 2026-12-08: iCloud sync of history and meetings (issue #83)

| Choice | Rejected | Why |
|---|---|---|
| One compressed file per record in iCloud Drive › WonderWhisper › History and Meetings | CloudKit private database, an app iCloud container | Both need an iCloud entitlement, a portal container and a Developer ID provisioning profile the release does not carry. The plain folder already carries settings sync and needs nothing new. |
| Text and metadata only; audio and screenshots stay on each Mac | Sync audio | About 230 MB per long meeting and 500 MB of dictation audio here; against the app's lightness goal. Adding it later means uploading the CAF/WAV files beside each record and downloading them on demand. |
| Last writer wins per record by local file modification date | Per-field merge, Lamport versions | One person on their own Macs; records are edited on one Mac at a time. Dates need no new field in `HistoryEntry` or `MeetingSession`. |
| Last writer wins by each Mac's clock, with the cloud check and write in one coordinated write and conflict versions merged next pass | CloudKit private database with server change tokens | Accepted limit for a personal app on a few Macs: there is no server transaction, so ordering rests on Mac clocks and iCloud Drive's conflict versions. CloudKit would give server-side ordering but needs an iCloud entitlement, a portal container and a Developer ID provisioning profile the release does not carry. |
| Upload only when the synced fields' hash changed | Upload whenever the file date moved | Exports and other local-only re-saves move the date; uploading them would let a stale copy beat a real edit. |
| Dates from two Macs' clocks are compared as they are | Clock-skew correction | A Mac whose clock runs ahead can make its earlier edit beat a later one on another Mac; that is the worst case. Deletes don't depend on dates, and a live version always survives, so nothing vanishes or comes back. |
| Resume is blocked for a meeting whose audio is on another Mac | Allow it | Recovery would rebuild the transcript from only the new audio and replace the synced one. |
| A tombstone always wins, even over a later edit, and is kept | Last writer wins for deletes, expiring tombstones | A deleted record must never come back; tombstones are about 150 bytes. |
| History syncs only the newest `history.maxEntries` (a synced setting) over local and cloud, and never removes cloud files | Sync all history; trim the cloud to the window | Retention keeps applying on each Mac. A record removed locally without a user delete is never downloaded again, so retention and sync can't loop. Trimming the cloud raced with deletes: a record that re-entered the window after a delete had lost its newest copy. Retention still wins locally: an edit made outside the window that retention removes before the next pass never syncs. |
| A seeded interleaving test over the real engine is the merge gate | More example tests per review finding | Each pass is driven across 3 Macs with clock skew, evicted and unreadable files, conflict versions, other Macs writing mid-pass and cancelled passes; the engine walks records in sorted order so a failing seed replays exactly. |
| Meetings sync only when finished and idle on this Mac | Sync live meetings | A live or processing meeting changes constantly and loading one marks it interrupted; a busy meeting is retried next pass. |
| A 60 s poll plus a pass after each delete and on enable | `NSMetadataQuery` or a file presenter on the folders | A poll of two folders is cheap (only changed files are read) and simple; seconds of latency don't matter for history. |
| Separate per-Mac toggle beside "Sync settings with iCloud", default off | Ride on the settings toggle | Some people want settings to match but history to stay put; history holds what they dictated. |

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
