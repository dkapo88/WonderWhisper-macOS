# Claude Code Instructions

## Project Overview
WonderWhisper is a macOS dictation app built with SwiftUI. It provides voice-to-text transcription via Groq Whisper or local Parakeet, with optional LLM processing through OpenRouter.

## Quick Reference

### Build & Run
```bash
# Single check: run before every push (secret scan, Python tests, build, full test suite, dead code)
Scripts/check.sh

# Dead-code check alone (needs `brew install periphery`); see AGENTS.md for the baseline
Scripts/check-deadcode.sh

# Build
xcodebuild -project "WonderWhisper.xcodeproj" -scheme "WonderWhisper" -configuration Debug -skipPackagePluginValidation build

# Run tests
xcodebuild -project "WonderWhisper.xcodeproj" -scheme "WonderWhisper" -destination 'platform=macOS' -skipPackagePluginValidation test

# Run single test
xcodebuild -project "WonderWhisper.xcodeproj" -scheme "WonderWhisper" -destination 'platform=macOS' -skipPackagePluginValidation test -only-testing:WonderWhisperTests/TestClass/testName

# Launch script-built app
open build/Build/Products/Debug/WonderWhisper.app
```

### Key Directories
- `WonderWhisper/` - Main app source (SwiftUI views, view models, services)
- `WonderWhisperTests/` - Unit tests (Swift Testing framework)
- `Scripts/` - Build helper scripts

### Core Architecture
- `DictationViewModel` - Main orchestrator (recording → transcription → LLM → insertion)
- `AudioRecorder` - Audio capture
- `ScreenContextService` - Screen capture for context
- `InsertionService` - Text insertion into active apps
- `HotkeyManager` / `PromptHotkeyManager` - Global keyboard shortcuts
- Providers: `GroqTranscriptionProvider`, `ParakeetTranscriptionProvider`, `OpenRouterLLMProvider`

## Coding Standards

### Swift Style
- 2-space indentation
- ~100 character line limit
- PascalCase for types, camelCase for functions/variables
- One primary type per file, filename matches type
- Avoid force unwraps; use `guard` or optional chaining
- Use `do-catch` or `throws` for error handling

### Import Order
1. Foundation
2. Apple frameworks (SwiftUI, AVFoundation, etc.)
3. Third-party (if any)
4. `@testable import` in tests only

### Testing
- Uses Swift Testing framework (`@Test` annotation, `#expect` assertions)
- NOT XCTest
- Descriptive function names: `func audioPreprocessorProducesNormalized16BitOutput()`

## Commit Guidelines
- Imperative mood: `fix: handle microphone permission denial`
- Never add Claude as co-author or reference Claude in commit messages

## Important Files
- `AGENTS.md` - Detailed project guidelines and changelog
- `datamodel.md` - Data model reference
- `docs/spec.md`, `docs/decisions.md`, `docs/webhooks.md` - Product spec, decisions, webhooks guide
- `docs/design-system.md` - Design tokens, shared components and UI rules (new UI uses them)

## Design
- Paper is the source of truth for look and flow: https://app.paper.design/file/01M6GKS8FVWXGT8D1EYZP0F4DQ
  (pages per screen, for example "Meetings › Webhooks"). Take design values from the Paper file, not
  screenshots.

## Security
- API keys stored in macOS Keychain via `KeychainService`
- Never commit secrets
- User data remains in `~/Library/Application Support/HermesWhisper/` for upgrade compatibility.
- The WonderWhisper product name intentionally retains the Hermes-era bundle identifier,
  UserDefaults domain, Keychain service, and storage root so existing settings and permissions survive.
