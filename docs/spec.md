# WonderWhisper product spec

Paper is the source of truth for look and flow:
<https://app.paper.design/file/01M6GKS8FVWXGT8D1EYZP0F4DQ>. Each section below names its Paper
page. Take design values (copy, colours, spacing) from the Paper file, not from screenshots.
Decisions and the alternatives they rule out are in [decisions.md](decisions.md).

## Transcription

Paper pages "Settings › Transcription" (Soniox V6 selected, the dictation model menu, spoken
formatting commands notes) and "Meetings › Transcription" (Soniox V6 Cloud selected, the meeting
engine menu). Issue #23.

### Engines

- Dictation engines: Parakeet (on-device), Qwen3-ASR 0.6B (on-device), Groq Whisper Turbo,
  Soniox V6 (Real-time Cloud), OpenRouter Voice, Grok STT / xAI and Grok STT / xAI Streaming.
- On-device dictation models: Bark Clean (default for new installs), Parakeet Unified, Parakeet
  Ultra and Nemotron Unified (25 European languages, punctuated, automatic language detection).
  Each downloads only when the user chooses it. Nemotron Unified does not use vocabulary boosting
  (the boosting model is English) and is not a meeting engine.
- OpenRouter Voice defaults to `openai/gpt-transcribe`. OpenAI shuts down `gpt-4o-mini-transcribe`,
  `gpt-4o-transcribe` and `whisper-1` on 26 Feb 2027; a saved or overridden retired id is moved to
  `gpt-transcribe` when settings load and again when the request is built. Custom ids are kept.
- Meeting engines: Parakeet Unified (On-device), Soniox V6 (Cloud) and Grok Voice Transcribe 2.0
  (Cloud).
- Soniox dictation and both live meeting streams use `stt-rt-v6`. Saved model values that are
  empty, `soniox-streaming` or `stt-rt-v3`/`v4`/`v5` run as `stt-rt-v6`; any other explicit value
  is sent as is. Persisted engine ids (`soniox-streaming`, `soniox-separate`, `soniox`) never
  change.
- Every Soniox WebSocket sends the key in the `Authorization: Bearer` header. The start message
  carries model, audio format, sample rate, channels, language hints, language identification,
  endpointing, diarization and `context` (`general` facts and `terms`), never the key. The
  context is cut to 10,000 characters of JSON (`SonioxContext`): terms are dropped from the end
  first, then general facts; general holds at most 8 facts of at most 200 characters.
- Meeting streams: the microphone is never diarized, the call side is. Both send the same
  `context.terms`: the user and attendees first, then the user's vocabulary and spelling
  correction targets (case-insensitive duplicates removed, at most 100 terms of at most 50
  characters); no fixed terms are added. Both also send `context.general` from what is known
  before the call: the topic (a title the user gave, never a dated placeholder), the user's name,
  the other attendees, organisations from attendee email domains and the meeting app.
- Dictation streams send `context.general` with the user's name and the frontmost app, both
  read synchronously when recording starts. Screen context is never waited for: its capture
  starts after the stream and is not part of the start message.
- When a Soniox meeting loses both live streams, recovery sends both retained tracks to
  `stt-async-v6` with the same terms policy, evaluated once when recovery starts (live context is
  not stored, so recovery does not replay the exact historic terms). If that fails, local
  Parakeet recovery is used.

### Dictation context for cleanup

- The selection and the focused text field are read once, when recording starts, whether or
  not Screen Context is on. What that read finds (including nothing) is what the dictation
  uses; nothing is read again after the transcript arrives. With a selection, the focused field
  is not read.
- The selection is copied through the clipboard (and the clipboard restored) only when
  Accessibility cannot read the app's selection. "Nothing is selected" never triggers a copy.
- The cleanup request carries at most 12,000 characters of selected text and 6,000 characters
  of the focused field. A longer field is cut to a window around the cursor (about two thirds
  before it), with a note on each side that was cut. History keeps the whole field.
- Screen terms come in two tiers: terms extracted locally as soon as the screen has been read,
  replaced by Apple Intelligence terms if those are ready before the transcript. Terms that are
  ready are used without waiting; with none yet, cleanup waits at most 500 ms for the first.
  The capture's size and recognition level are never reduced for speed. Terms for the same
  window are reused for 15 seconds.
- The clipboard is restored after a paste from a complete snapshot (every item and type). The
  snapshot may be taken while recording and is used only if the clipboard has not changed since.

### Dictation cleanup request

- The default cleanup model is `moonshotai/kimi-k2.6` on OpenRouter. A stored earlier default
  that OpenRouter no longer serves (`moonshotai/kimi-k2-0905`, `moonshotai/kimi-k2-instruct`)
  loads as the current default; any other model the user picked, and any `vercel:` or local
  model, is kept.
- Cleanup is a streamed request. The text is pasted only when the answer is complete: an answer
  that stops early, or that the provider cut off (length or content filter), is discarded and
  the transcript is pasted as spoken, exactly as when cleanup fails.
- The cleanup timeout (10 seconds unless changed) limits how long the provider may be silent,
  before its first token and between chunks. It does not limit the whole answer, so a long
  dictation that keeps arriving is never cut off.
- When the first token is later than this model normally takes, one second request is sent and
  whichever answers first is used. A request that fails outright is not retried.
- With Reasoning set to "Omit" (the default), the Dictation prompt asks the model not to
  reason. A level chosen in Settings, or on the prompt itself, is sent as chosen. A model that
  refuses the field is asked again without it and remembered on this Mac.
- With provider routing on "Auto" (the default), dictation cleanup asks OpenRouter for the
  provider with the lowest latency for transcripts up to 150 words and the highest throughput
  above. "Latency" and "Throughput" are sent as chosen. Other requests on "Auto" send no
  preference.
- No output-length cap is sent.

### Spoken formatting commands

- Applied by the default dictation cleanup rules whenever LLM cleanup runs, whatever the
  transcription engine: "new line" (one line break), "new paragraph" (blank line), "period" or
  "full stop", "comma", "question mark", "exclamation mark", and "scratch that".
- "Scratch that" drops only the sentence spoken just before it in the same dictation, never
  earlier dictations, selected text or anything else in the app.
- Literal and quoted uses stay as words ("the trial period", "type the words new line").
- Cleanup failed, or cleanup off: the words are inserted as spoken. Meeting transcripts and
  notes never apply these commands.
- Cleanup off with "Spoken commands without cleanup" on (Settings → General, default off): only
  a command the transcriber wrote as a sentence of its own counts. "New line." becomes a line
  break, "New paragraph." a blank line, and "Scratch that." removes the sentence before it in the
  same dictation (nothing when that sentence's start is uncertain, as after "Dr."; at the start
  of a dictation it only drops itself). Applied before the spelling rules. All other text,
  including its line breaks, spacing and casing, is inserted as transcribed; there is no
  mid-sentence spoken punctuation. A leading or final spoken break is pasted as plain text.
- A saved rules text that exactly matches an earlier default is upgraded to the new default once.
  Edited rules, prompt templates, header, footer and every other setting stay as saved.

## Meetings › Live window › Ask

No Paper frame: styled from the live window's existing components (issue #33).

### Why

During a call the user wants to ask about what has been said (summarise, pull something out,
answer a question) and, when it concerns earlier meetings, have the answer draw on their Obsidian
notes.

### Behaviour

1. **Tab.** The live meeting window's picker reads Transcript, Ask, Context, Notes. Transcript
   stays the default. The transcript keeps updating while Ask is open or an answer is streaming,
   and an answer keeps streaming when you switch tabs.
2. **Chat.** A text field ("Ask about this meeting…"), Return sends, earlier questions and answers scroll above. States: "Searching your notes…",
   "Thinking…", the answer streaming in (with a stop button), an error with Retry and Dismiss, and
   "No AI provider configured" with Open Settings when the meeting-notes model has no key. A
   stopped answer is not kept. An answer whose stream closes before the provider marks it
   finished (`[DONE]` or a `finish_reason`) is an error with Retry; the partial text is not kept.
3. **Context per question.** Rebuilt for every question from the meeting so far: title, start
   time, who is Me (the microphone) and who is Them (named or "Speaker n"), invited attendees,
   every turn as `[mm:ss] Name (Me|Them): text`, and words still being transcribed. Follow-ups
   send the last 8 turns of the chat (answers cut at 3,000 characters).
4. **Long meetings.** Up to about 90,000 characters of the most recent turns go in word for word.
   Earlier turns go in condensed, each cut to its first sentence (at most 140 characters) with
   time and speaker; if that is over about 24,000 characters, turns are sampled evenly and the gaps
   are marked "[… n turns left out …]". No extra model call.
5. **Obsidian notes.** With an Obsidian vault set in Settings › Meetings and "Search my Obsidian
   notes" on, each question searches the vault read-only (Markdown only, hidden folders skipped,
   every file resolved to its real path and kept inside the vault's real path, so `..`, absolute
   paths and symlinks pointing outside are refused). Meeting notes (the export folder, a
   `Meetings` folder, or `tags: meeting`/`type: meeting` front matter) rank first. Up to 4
   excerpts of at most 1,800 characters go with the question. The model ends with a `Sources:`
   line giving the vault path of each note it used; notes that were sent and cited (by path, or
   by title when only one sent note has it) show as "From your notes" chips that open the note in
   Obsidian. A cited name that matches no sent note, or two of them, leaves the line visible.
   Nothing in the vault is ever written.
6. **Switch.** "Search my Obsidian notes" sits above the field, on by default, remembered per Mac.
   With no vault set it is off and disabled with "Choose an Obsidian folder in Settings →
   Meetings to search your notes." Off: no vault object is created, nothing is read or sent.
7. **Provider.** The meeting-notes model (`meeting.notes.model`), its gateway (OpenRouter, or
   Vercel AI Gateway for `vercel:` models) and the existing Keychain key. Transcript and note
   excerpts go only to that provider and only when a question is sent. Saving a key in Settings
   makes an open Ask tab ready straight away, without reopening it.
8. **Never blocks capture.** Context and search run off the main actor; streamed text updates
   only the Ask tab, at most about 16 times a second.
9. **Saved with the meeting.** Finished turns are saved in the meeting record (`askTurns`, see
   `datamodel.md`); a resumed meeting shows its earlier chat. The chat is not exported to Obsidian
   or webhooks.

Out of scope: asking about past meetings from the meetings list, voice questions, web search,
embeddings or background indexing of the vault.

## Integrations › MCP server

No Paper page: styled from the existing Settings components. Issues #38 and #39. Full guide in
[mcp.md](mcp.md).

- A read-only MCP server (Streamable HTTP, stateless, JSON replies) inside the app, off by
  default, on `http://127.0.0.1:<port>/mcp` (default port 7373). It binds 127.0.0.1 only;
  tailnet access is Tailscale Serve, set up by the user outside the app.
- Tools: `list_meetings`, `get_meeting` (notes, optional paged transcript with me/them speaker
  sides), `search_meetings` (excerpts). Nothing creates, changes, deletes, sends or triggers.
- Every request needs `Authorization: Bearer <token>`. The token (32 secure random bytes) lives
  in the Keychain under the app's existing service; Regenerate invalidates the old one at once.
  `Host` must be a localhost form on the port or the user's Tailscale hostname; a foreign
  `Origin` is refused.
- Limits: 16 KB headers, 64 KB body, 16 connections, 10 s / 30 s / 60 s timeouts, 429 after 10
  failed token checks a minute (the right token still works).
- Meetings are read straight from the meeting store without writing; ids must be UUIDs that
  resolve inside the store. Meetings pending discard are never served.
- Settings: on/off, status (running, stopped, port in use with Try Again), port, local URL with
  Copy, masked token with Reveal, Copy and Regenerate, optional Tailscale hostname with the
  remote URL, and a "How to connect" example with a placeholder token.
- Public access (#39): Make Publicly Reachable… (confirmation) runs a foreground Tailscale
  Funnel on port 443 of this Mac's tailnet name, forwarding to 127.0.0.1, as a child process
  that ends with the app. Refused unless the server is running on its port and a full-strength
  token is in place. Persistent Funnel routes to the port are removed, never trusted. While on, a "Publicly reachable" warning with Turn Off Public
  Access sits at the top of the page. Requests marked `Tailscale-Funnel-Request` get 403 unless
  public access is on, need the token, lock out after 5 failures a minute with doubling waits up
  to 15 minutes, and are capped at 60 a minute.
- Access log: the last 200 requests in memory (time, Local/Public, method, MCP method and known
  tool name, status, outcome), never tokens, addresses or arguments, with Clear.

## Meetings › Webhooks

Paper page "Meetings › Webhooks": the webhook editor with a MausBot address pasted (new
webhook), the webhook list statuses (including orange "ignored" and grey "setup check only"
rows), and behaviour notes. Issue #20.

### Why

Meeting webhooks were first tuned for a receiver that only kept the first ~4,000 characters of
a request. MausBot (OpenMausBot) webhook automations work differently:

- Each accepted request starts its own bot run: at most 3 unfinished runs per automation, then
  HTTP 429 (no `Retry-After`); at most 10 requests a minute.
- The run sees the payload only inside its prompt, re-indented as JSON with 2 spaces and cut at
  48,000 characters. Bodies over 256 KB are refused with 413.
- Duplicates are detected by `Idempotency-Key` (also `X-Webhook-Id`, `Webhook-Id`). Event
  filters read `X-GitHub-Event` first, then `X-Webhook-Event`, `X-Event-Type`, `CE-Type`.
- The address carries its secret in the path (`/hooks/wh_<id>/whsec_<secret>`); MausBot also
  accepts it as `Authorization: Bearer <secret>`.
- Success is `202` with JSON `{accepted, runId, deliveryId, duplicate, ignored}`, or
  `{captured: true}` when the automation is still off and only stores the request as a setup
  check.

The outcome for the user: a meeting note reaches a MausBot automation in full, once per
request, with honest statuses, and the receiving bot can put a long note back together exactly.

### Behaviour

1. **Headers.** Every request (completed, resent, test; split or not) also sends
   `Idempotency-Key` and `X-Webhook-Event: <event>`. Body `deliveryId`, `Idempotency-Key` and
   `X-WonderWhisper-Delivery` are one identical string (the body's form, an uppercase UUID).
   Retries of one request repeat it; resends get new ids. Signature and the other
   `X-WonderWhisper-*` headers are unchanged. Custom headers can't use `Content-Type`,
   `Idempotency-Key`, `X-Webhook-Event` or `X-WonderWhisper-*` (any case); for a MausBot address
   also not `X-GitHub-Event`, `X-Event-Type`, `CE-Type`, `X-Webhook-Id` or `Webhook-Id`. A saved
   header that is now reserved is not sent and the editor flags it.
2. **Receiver reply.** For a 2xx response at most 4 KB of the body is read. Only literal JSON
   booleans count:
   - `ignored: true`: delivered, orange warning "Reached <name>, but it ignored this event
     type", no retry.
   - `captured: true`: delivered, grey "Reached <name>. Its automation is off, so it saved this
     as a setup check only", no retry.
   - `duplicate: true`, a body over 4 KB, not JSON, not an object, `"true"` strings, and a body
     read failure after the 2xx status: a normal "Sent".
   - Redirects stay refused. The body is never stored, logged or put in an error message; the
     delivery record keeps only the outcome. A split send's row looks at the newest record of
     every part: any ignored or captured part shows that status.
3. **MausBot address in the editor.** Recognised only when the whole URL is a complete MausBot
   address on a host the URL validator accepts: path `/hooks/wh_<id>/<secret>` where the secret,
   percent-decoded once, is `whsec_` plus 43 base64url characters. A partly typed secret is left
   alone.
   - The secret leaves the URL at once and becomes a masked `Authorization: Bearer <secret>`
     header draft, replacing any Authorization draft whatever its case. It reaches the Keychain
     only on Save; Cancel discards it. If the URL then points to another destination, an
     Authorization header filled this way is cleared.
   - Green badge under the URL: "MausBot address recognised. Its secret moves to the
     Authorization header below and is saved in Keychain on Save."
   - New webhook only, once per draft: Full note, split on, max body 40,000 bytes, 30 s between
     parts, 30 s between notes, with the line "MausBot settings applied: the full note in parts
     of up to 40,000 bytes, 30 seconds apart, so MausBot reads every part in full. You can change
     them." above the existing Delivery footnote. Editing an existing webhook never changes
     delivery settings.
   - Name placeholder "MausBot". The max body label reads "Max body size (bytes)". The custom
     headers footnote lists the reserved names.
   - Any other address: no badge, no settings line, no automatic header.
   - No migration: an address saved earlier with its secret keeps working.
4. **48,000-character guard (MausBot addresses).** Before sending, each part's length as MausBot
   shows it (JSON re-indented with 2 spaces, counted in UTF-16 code units as JavaScript does)
   must stay at or under 47,000 (48,000 less a safety margin). The Markdown is cut into smaller
   parts when needed. If even a part without any Markdown can't fit (for example a huge
   attendee list), or splitting is off and the single body would be cut, the send fails with a
   "Too long for MausBot" status instead of sending. Resends check the same limit.
5. **Part checksum.** Each split part carries `part.sha256`: lowercase hex SHA-256 of the part's
   Markdown chunk (UTF-8, without the end-marker suffix). Additive; `schemaVersion` stays 1.
6. **Receiver helper.** `Scripts/webhook-receiver/assemble_meeting_note.py` (Python 3 standard
   library, nothing MausBot-specific) checks the end marker and `part.sha256`, stores each part
   atomically under `<store>/<sendId>/`, and, under a per-send lock, writes the assembled note
   and a completion record exactly once when every index from 1 to total is present. It prints
   one JSON status line (`waiting`, `complete`, `already_complete`, `mismatch`, `conflict`,
   `invalid`) and flags a `meeting.note.resent` note that already has a completed earlier send.
   See [webhooks.md](webhooks.md).

Out of scope: switching on the real receiving automation, migrating saved endpoints, reply
handling for receivers other than MausBot's reply shape, other payload changes.
