# Decisions

Product and technical decisions, newest first, with what they rule out. The behaviour itself is
in [spec.md](spec.md).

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
