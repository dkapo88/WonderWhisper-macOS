# Decisions

Product and technical decisions, newest first, with what they rule out. The behaviour itself is
in [spec.md](spec.md).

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
