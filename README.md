<p align="center">
  <img src="docs/assets/wonderwhisper-icon.png" width="96" alt="WonderWhisper app icon">
</p>

<h1 align="center">WonderWhisper</h1>

<p align="center">
  <strong>Native voice dictation, meeting intelligence, and local-first AI for macOS.</strong>
</p>

<p align="center">
  <a href="https://github.com/Smash-Dash/WonderWhisper-macOS/releases/latest"><img src="https://img.shields.io/github/v/release/Smash-Dash/WonderWhisper-macOS?display_name=release&style=flat-square" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-15.5%2B%20Apple%20Silicon-121214?style=flat-square&logo=apple&logoColor=white" alt="macOS 15.5 or newer on Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3A3A3D?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">
  <img src="docs/assets/wonderwhisper-hero.png" alt="WonderWhisper: Native voice dictation and meeting intelligence for macOS">
</p>

WonderWhisper is a lightweight, dark-first SwiftUI app for Apple Silicon Macs. Dictate into any text field, transform text with Command Mode, record and review meetings with speaker separation, sync across your Macs with iCloud Drive, and expose meeting notes to AI agents over MCP. Everything starts on device with zero required API keys, and cloud models remain strictly opt-in.

![WonderWhisper main window showing the unified Timeline, dark sidebar, and update control](docs/assets/screenshots/main-timeline.png)

## Highlights

| Area | What it does |
| --- | --- |
| **Dictation & Command Mode** | Global hotkeys, on-device and real-time cloud transcription, spoken formatting commands, backup-WAV fallback, and optional LLM cleanup or text transformation. |
| **Meeting Notes** | Separate microphone and Core Audio system-audio capture, Me/Them speaker separation, live floating HUD with Transcript, Ask, Context, and Notes tabs, Obsidian export, and selective webhooks. |
| **iCloud Sync** | Opt-in iCloud Drive sync for settings and for dictation history and meeting notes across Macs, while audio recordings and API keys stay local. |
| **MCP Server** | Read-only local MCP server for AI agents, with optional Tailscale Serve for your tailnet and app-owned Tailscale Funnel HTTPS for cloud connectors like Claude.ai. |
| **Native Footprint** | Built in SwiftUI with a calm dark-neutral interface, idle model unloading, and Developer ID signed Sparkle updates with a quiet sidebar update control. |

## System-wide dictation

Focus any text field on your Mac, hold the Dictation hotkey (`Fn/Globe` on fresh installs), speak, and release. Command Mode (`Right Option`) treats your voice as an instruction over selected text, a recently copied value, local screen OCR, and your custom vocabulary.

- **Real-time cloud & on-device engines:** Stream with Soniox V6 (`stt-rt-v6`), which receives rich `context.general` metadata (user name, active app, and for meetings: topic, attendees, and attendee email domains) alongside your custom vocabulary terms. Switch freely between Soniox V6, Groq Whisper Large V3 Turbo, xAI Grok Speech-to-Text, OpenRouter Voice, Cohere Transcribe 2, or private on-device models (Parakeet, Qwen3-ASR 0.6B, Cohere Transcribe 2 Nano).
- **Reliable capture pipeline:** Every streaming dictation writes a local 16 kHz backup WAV in parallel and falls back to it automatically if a stream fails or returns empty. An adaptive release tail avoids clipping final words, and a silence gate skips empty clips.
- **Fast starts with Bluetooth & media:** Enable **Keep microphone warm** (**Settings > Audio**, 30 s, 2 min, or 5 min) to avoid Bluetooth headset call-mode delays between dictations; the hold releases automatically on sleep, screen lock, or meeting start. **Mute system audio while recording** runs asynchronously so capture starts immediately without waiting on speaker mute.
- **Spoken formatting commands:** Say `new line`, `new paragraph`, or `scratch that` (plus punctuation commands when LLM cleanup is active). When LLM cleanup is off, turn on **Spoken commands without cleanup** in **Settings > General** to handle standalone `new line`, `new paragraph`, and `scratch that` offline.
- **Flexible LLM cleanup:** Clean up dictation or run Command Mode through OpenRouter, Vercel AI Gateway, or a local OpenAI-compatible server (Ollama, LM Studio). Use **Compare Models** from the header menu or any Timeline entry to evaluate outputs side by side.

## Meeting notes

Start a meeting manually from the **Start Meeting** button or let WonderWhisper detect Google Meet, Slack Huddles, Zoom, and other configured calling apps automatically.

![Live meeting companion showing the Transcript and Ask tabs with Obsidian note citations](docs/assets/screenshots/meeting-companion.png)

- **Dual-track capture:** Microphone audio and a private Core Audio system-audio tap are recorded as separate, durable 1-minute CAF segments, so remote voices are captured cleanly regardless of headphones or output volume.
- **Me/Them speaker separation:** Everything on your microphone is attributed to you, while the call side is split into individual voices live with Soniox V6 or Grok Voice Transcribe 2.0, or via an on-device diarization pass after Parakeet Unified meetings. Rename, merge, or accept attendee-constrained name suggestions from the meeting page.
- **Call-app & device-change resilience:** Automatically detected meetings follow the calling app's active microphone when set to System default. System-audio capture rebuilds across output-device switches and wake, and microphone stream stalls or drops restart automatically instead of cutting the meeting short. Built-in microphone noise gating and auto-gain keep quiet inputs clear.
- **Live floating HUD:** Follow the call across four tabs (**Transcript**, **Ask**, **Context**, and **Notes**), mute microphone transcription without stopping audio capture, or collapse the panel to a compact recording pill.
- **Ask during the call:** Chat with your configured meeting model about what has been said so far, with optional read-only search across your Obsidian vault and clickable source citations.
- **Obsidian export & selective webhooks:** Export finished notes and transcripts as Markdown straight into your vault. Configure one or more endpoints in **Settings > Meetings > Webhooks** to POST finished notes as JSON, choosing full note or summary-only content per endpoint, optional paced multi-part splitting with SHA-256 checksums, HMAC-SHA256 signatures, Keychain-stored headers, MausBot support, and a delivery log. See [docs/webhooks.md](docs/webhooks.md) for payload details and the receiver helper.

![Redesigned meeting detail page with speaker chips, manual notes, structured summary, and Export to Obsidian](docs/assets/screenshots/meeting-detail.png)

## Transcription and AI models

Speech recognition and LLM post-processing are configured independently in **Settings > Transcription** and **Settings > Models**. Local models check free disk space before downloading and release memory automatically when idle (**Keep model in memory**, default 10 minutes).

| Engine | Where it runs | Notes |
| --- | --- | --- |
| **Parakeet (Bark Clean / Unified / Unified Live / Ultra / Nemotron Unified)** | On device | Default no-key engine. Bark Clean (English) removes filler words and false starts; Unified powers meetings and batch dictation; Unified Live streams live text on device; Ultra and Nemotron Unified add multilingual coverage. Bark Clean and Unified support on-device vocabulary boosting. |
| **Qwen3-ASR 0.6B** | On device | Multilingual MLX offline dictation model with startup integrity checks and safe fallback if a decode fails. Dictation only. |
| **Cohere Transcribe 2 Nano (Local)** | On device | Core ML offline dictation model with the same idle-unload lifecycle as Parakeet. Dictation only. |
| **Soniox V6 (`stt-rt-v6`)** | Cloud | Low-latency real-time streaming for dictation and dual-stream meetings with `context.general`, custom vocabulary terms, and call-side diarization. |
| **Groq Whisper Large V3 Turbo** | Cloud | Fast batch upload transcription for dictation and fallback recovery. |
| **xAI Grok Speech-to-Text / Grok Voice Transcribe 2.0** | Cloud | Batch or streaming dictation, plus two-channel meeting transcription with live diarization. |
| **OpenRouter Voice** | Cloud | Speech-to-text models through OpenRouter (default `openai/gpt-transcribe`). |
| **Cohere Transcribe 2 & 2 Nano** | Cloud | Batch upload transcription for dictation. |

Add names, acronyms, and spelling corrections on the **Vocabulary** page. Terms boost recognition on device in Parakeet (Bark Clean and Unified) and are passed as spelling hints to supported cloud engines and LLM cleanup.

## iCloud sync across Macs

Both sync switches live in **Settings > General > iCloud** and are off by default:

- **Sync settings with iCloud:** Syncs vocabulary, prompts, added models, shortcuts, and preferences through `iCloud Drive/WonderWhisper/settings.json` with per-key versioned merges and conflict backups. API keys stay in each Mac's Keychain, and per-Mac choices (microphones, folders, selected model, integration endpoints) stay local.
- **Sync history and meetings:** Publishes each Mac's dictation history and meeting notes into its own folder under `iCloud Drive/WonderWhisper/Records/` so other Macs show them read-only with origin labels and delete propagation. Audio files and screenshots never leave the Mac that recorded them.

## MCP server for AI agents

WonderWhisper includes a built-in, read-only Model Context Protocol (MCP) server for your meetings, off by default in **Settings > Integrations > MCP server**.

![Redesigned Settings window showing the sidebar and Integrations MCP server configuration](docs/assets/screenshots/settings-mcp.png)

- **Read-only tools:** Exposes `list_meetings`, `get_meeting` (notes plus paginated transcripts with `me`/`them` speaker sides), and `search_meetings`. No tool records, edits, deletes, or sends anything.
- **Localhost & tailnet access:** Binds strictly to `127.0.0.1` (default port `7373`) and requires a Keychain-stored `Authorization: Bearer <token>` on every request, with `Host` and `Origin` validation. Pair with Tailscale Serve for private tailnet access.
- **Public HTTPS via Tailscale Funnel:** Opt in with **Make Publicly Reachable** to expose the endpoint over HTTPS for cloud-hosted agents such as Claude.ai custom connectors. WonderWhisper runs Tailscale Funnel as a foreground child process under a watchdog so the public route ends when you turn it off or quit the app, and refuses Funnel traffic unless public access is active.
- **Rate limits & redacted access log:** Public traffic is capped at 60 accepted requests per minute and applies escalating failed-auth lockouts (5 failures per minute, doubling up to 15 minutes while the valid token keeps working). The in-memory access log records the last 200 requests (local/public, method, known tool name, status, auth outcome) without ever storing tokens, addresses, or query text.

Full setup instructions, Claude Code / Claude.ai examples, and security details are in [docs/mcp.md](docs/mcp.md).

## Optional integrations

### Beeper

Under **Settings > Integrations > Beeper**, connect to Beeper Desktop's local API to send transcribed voice messages into configured chats and monitor replies in a compact floating window.

## Interface and navigation

The redesigned main window keeps everything in one dark-neutral workspace:

- **Sidebar:** Timeline filters (**All**, **Dictations**, **Commands**, **Meetings**) with counts, **Set up** pages (**Dictation**, **Command**, **Vocabulary**), and a footer row with **Settings** and a quiet update control (a refresh icon for background checks, or a filled **Update** capsule when a signed Sparkle update is waiting).
- **Header:** Page title, inline search, a **More** menu (Compare Models, meeting detection, Settings), and **Start Meeting**.
- **Settings (`Cmd+,`):** Native sidebar navigation across **General**, **Transcription**, **Models**, **Audio**, **Meetings**, **Shortcuts**, **Integrations** (`Beeper` and `MCP server` tab bar), and **Permissions**.

## Privacy model

| Data or operation | Default behaviour | Leaves your Mac only when |
| --- | --- | --- |
| Microphone and system audio | Captured and segmented locally | A cloud transcription engine is selected. |
| Parakeet, Qwen, or Cohere Nano | Audio stays on device | Resulting text is sent to a cloud LLM for cleanup, notes, or live Ask/Context. |
| Dictation history and meeting notes | Stored locally | You enable iCloud record sync, cloud notes, webhooks, or an MCP client reads them. |
| Obsidian vault search | Ranked locally, read-only | Live Context or live Ask with note search sends bounded matching excerpts to your selected LLM. |
| API keys and MCP bearer token | Stored in macOS Keychain | Never synced or written to logs or preference files. |

Local data is stored under `~/Library/Application Support/HermesWhisper/`. The legacy directory name and bundle identity are retained so upgrades preserve macOS permissions, history, meetings, settings, and Keychain credentials.

## Install

WonderWhisper requires **macOS 15.5 or newer** on Apple Silicon.

### Homebrew

```sh
brew install --cask dkapo88/tap/wonderwhisper
```

### Manual download

1. Download the latest signed and notarized DMG from [GitHub Releases](https://github.com/Smash-Dash/WonderWhisper-macOS/releases/latest).
2. Drag **WonderWhisper.app** into `/Applications`.
3. Open **Settings > Permissions** and grant the permissions you need:
   - Microphone
   - Screen & System Audio Recording (for meeting system audio)
   - Accessibility and Input Monitoring (for global hotkeys and pasting)
4. Choose a transcription model in **Settings > Transcription** (Parakeet Bark Clean is the no-key default) and add API keys only for cloud providers you use.

### Updates

WonderWhisper uses Developer ID signed Sparkle updates with gentle reminders: daily background checks show an **Update** capsule in the sidebar footer and **Install Update...** in the menu bar instead of interrupting you with modal dialogs. You can also check on demand from the sidebar refresh button, the menu bar, or **Settings > General**. Code signatures are verified before installation so macOS permissions carry over.

### Upgrading from HermesWhisper

Quit HermesWhisper before installing WonderWhisper. Bundle identity and storage paths remain compatible, so permissions, Keychain keys, history, and meetings carry over automatically. Remove `/Applications/HermesWhisper.app` afterward so only one copy runs.

## Build from source

Requirements:

- Apple Silicon Mac running macOS 15.5 or newer
- Xcode with the macOS 15.5 SDK or newer (and the Metal toolchain for MLX: `xcodebuild -downloadComponent MetalToolchain`)

```bash
git clone https://github.com/Smash-Dash/WonderWhisper-macOS.git
cd WonderWhisper-macOS
open WonderWhisper.xcodeproj
```

Build and run checks from the command line:

```bash
Scripts/check.sh
```

Or run `xcodebuild` directly:

```bash
xcodebuild \
  -project WonderWhisper.xcodeproj \
  -scheme WonderWhisper \
  -configuration Debug \
  -skipPackagePluginValidation \
  build

xcodebuild \
  -project WonderWhisper.xcodeproj \
  -scheme WonderWhisper \
  -destination 'platform=macOS' \
  -skipPackagePluginValidation \
  test
```

The test suite uses Swift Testing (`@Test` and `#expect`) with isolated scratch storage and an in-memory Keychain.

## Project layout

```text
WonderWhisper/          SwiftUI views, services, audio capture, transcription providers, and MCP server
WonderWhisperTests/     Swift Testing unit, integration, simulation, and off-screen snapshot tests
Scripts/                Build, check, dead-code, release, appcast, and webhook-receiver helpers
docs/                   Product spec, design system, architecture decisions, MCP & webhook guides, and assets
```

## Troubleshooting

- **A hotkey does nothing:** Check Accessibility and Input Monitoring in **Settings > Permissions**, and verify no other app claims the shortcut.
- **Meeting has microphone text but no call audio:** Grant Screen & System Audio Recording permission and restart WonderWhisper.
- **Automatic meeting detection waits to start:** Browser calls require both calling-tab evidence and microphone activity to prevent false starts.
- **Bluetooth headphones drop audio quality during dictation:** Leave **Microphone** on **System default** in **Settings > Audio** so WonderWhisper prefers your Mac's built-in or wired mic, or keep **Keep microphone warm** set to **Off**.
- **Two menu bar icons appear after upgrading from HermesWhisper:** Quit and delete `/Applications/HermesWhisper.app`.

## Contributing

Focused pull requests and issue reports are welcome. Run `Scripts/check.sh` before pushing and never commit API keys, personal data, or local credentials.

## License

WonderWhisper is available under the [MIT License](LICENSE).

### Model credits

The Bark Clean dictation model is built on [NVIDIA Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), post-trained by Conway Research as [Underdog Bark 3.0 Clean](https://huggingface.co/ConwayResearch/Underdog-Bark-3.0-Clean), and converted to Core ML by [FluidInference](https://huggingface.co/FluidInference/bark-3.0-coreml). It is used under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) and downloaded from Hugging Face on first use; WonderWhisper does not redistribute it. On-device Core ML speech recognition runs through [FluidAudio](https://github.com/FluidInference/FluidAudio).
