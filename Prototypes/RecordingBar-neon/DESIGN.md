# Acoustic Filament — Recording Bar Design ("Gemini Neon" Take)

## The Idea (3 Sentences)
Instead of a symmetric equaliser driven uniformly by one loudness number, the bar suspends a physically simulated 1D acoustic string ("Acoustic Filament") inside a machined frosted-glass capsule. Syllable onsets derived from the live audio meter physically *pluck* the string, launching travelling wave ripples, dual harmonic overtone threads, a translucent silk veil, and tiny specular "resonance pearls" that bud on articulate crests and dissolve as speech decays. Every dictation lifecycle state—from calm listening glint through braided transcribing helix to drawn emerald checkmark or damped error shudder—morphs through continuous spring physics so any state can interrupt any other mid-flight without a visual pop.

## State Map (Fully Interruptible)
| State | Size (pt) | Visual & Motion Choreography | Controls |
|---|---|---|---|
| **Appear** | `32×14 → 152×28 → 124×28` | Drops `6.5 pt` from beneath the menu bar as a glass bead, unfurls elastically with a rim specular sweep, blooms the active mode label (`1.15 s`), then tucks to rest. | Cancel `×` + Finish `■` fade in after `80 ms` |
| **Listening** | `124 × 28` | Razor-thin calm filament with one serene luminous pearl gliding slowly (`0.35 Hz`) + gentle ambient floor breath. | Cancel `×`, Finish `■` + subtle 60 s progress arc |
| **Speaking** | `124…129 × 28` | Live 37-node coupled wave equation; whispers form a delicate 1st-mode arc, normal speech weaves overtones + pearls, loud bursts breathe width `+5 pt` and warm the caustic rim. | Same; hovering glides `+24 pt` (`148×28`) to show tabular timer |
| **Paused / Muted** | `124 × 28` | Filament flattens into soft amber dashes flanking a crisp twin-bar `‖` emblem; ring shifts amber. | Cancel `×` + Finish `■` |
| **Processing** | `~146–157 × 28` | Filament braids into a counter-phased indigo-cyan **prism helix** with a gliding comet pearl beside `"Transcribing"`. | Cancel `×` stays clickable to abort |
| **Done** | `~126–138 × 28` | Collapses cleanly into an emerald badge drawing a spring-animated checkmark beside `"Inserted"` + rim sheen sweep. | Buttons fade out |
| **Error** | `~134–148 × 28` | Crimson alert badge (`!`) + short reason (`"No speech"`) with a damped horizontal micro-shudder (`±3.5 pt`, 3 oscillations). | Click dismisses |
| **Cancelled** | `118 × 28` | Filament snaps slack to cool slate mist beside a muted `×` `"Cancelled"` cue, flowing straight into Dismiss. | Buttons fade out |
| **Dismiss** | `→ 44×16` | Controls fade first (`80 ms`), capsule contracts upward `-5.5 pt` and fades cleanly; `CADisplayLink` stops (`0%` CPU). | None |

## Size & Placement
- **Today's bar (`WaveformOverlayController`)**: `128 × 28 pt` (`256 × 56 px` @ 2× Retina).
- **This take at rest (`Listening`)**: **`124 × 28 pt`** (`248 × 56 px` @ 2×) — **4 pt narrower** (3.1% smaller footprint).
- **Modest temporary blooms**: Speaking bursts `+1…5 pt` (`129 pt` max), Hover Elapsed Timer `148 × 28 pt`, Appear Mode Banner `152 × 28 pt`, Processing/Done/Error `126…157 × 28 pt`; always settles cleanly back to `124 × 28 pt`.
- **Placement**: Lives top-centre `6 pt` below the menu bar (exact drop-in match). Because the pill is symmetric and `28 pt` tall, it also works naturally at **bottom-centre** (`14 pt` above the bottom edge / Dock) on tall or ultrawide displays (`placementEdge: .bottomCenter`).

## Motion, Materials & Accessibility
- **Springs**: Semi-implicit Euler second-order springs (`<= 1/240 s` sub-steps): Appear/Width `response 0.36 s, ζ 0.80`; Dismiss `response 0.24 s, ζ 0.96`; State morphs `response 0.24–0.30 s, ζ 0.86–0.95`; Checkmark draw `response 0.32 s, ζ 0.84`; Error shudder `response 0.11 s, ζ 0.26, v₀ 175 pt/s`; Color transitions `SpringRGB` (`response 0.28 s, ζ 1.0`).
- **Materials & Wallpaper Legibility**: Native `NSVisualEffectView` (`.hudWindow` dark / `.popover` light) masked via a 9-slice capsule `maskImage` to avoid rectangular blur artifacts, topped with a vertical smoked-obsidian (dark) or porcelain-alabaster (light) tint, an **outer contrast keyline** (`black @ 52%` dark / `16%` light) so the pill never vanishes on pure-white backgrounds, a **top-lit inner specular rim**, and a reactive inner caustic floor glow.
- **Palette**: Honors `OverlayPalette.signalRamp` (amber `#FFD15C` → coral `#FC6B70` in dark; deeper tangerine `#EB800F` → vermilion `#E03342` in light for WCAG contrast). Command mode shifts to iris-cyan (`#8FA3FF → #4CDEFA`); Processing to periwinkle-cyan; Done to emerald; Error to crimson.
- **Reduce Motion & Reduce Transparency**: Reduce Motion removes all wave oscillations, bounce, and error shake—replacing the filament with a calm glowing core whose thickness/luminance tracks the envelope and pure `85 ms` opacity cross-fades. Reduce Transparency swaps vibrancy for high-contrast opaque fills (`99%` alpha) and stronger `1 pt` borders. Full VoiceOver labels cover the pill and both buttons.

## Extra Functions (5 Proposed · 2 Built)
1. **Brief Mode / Prompt Identity Bloom *(Built)*** — Announces `"Dictation"`, `"Command"`, or custom prompt hotkey name for `1.15 s` on appear and subtly color-codes the filament, solving "which hotkey did I just hit?" without growing the resting bar.
2. **Hover-Revealed Tabular Elapsed Timer + Minute Progress Arc *(Built)*** — Hovering smoothly glides `+24 pt` to show monospaced `0:08` elapsed time while a subtle 60 s arc traces the Finish button rim even at rest.
3. *Active Microphone Hint (Proposed)* — Flash resolved input name (e.g., AirPods vs Studio Mic) if levels stay flat for 2 s.
4. *Pause / Resume Toggle (Proposed)* — Visually supported via `.paused`, waiting on `AudioRecorder` pause support.
5. *Inline Streaming Last-Words Ticker (Proposed)* — Fold `StreamingTranscriptOverlay` into a compact single-line ticker for Soniox/xAI (not built because default local Parakeet/Qwen engines have no live tokens).

## Measured Performance (Apple Silicon, 2× Retina `504×232 px` host)
| Scenario | Frame Time (avg / max) | CPU (% of 1 core) | Sustainable Ceiling |
|---|---:|---:|---:|
| **Live Speaking @ 60 fps** (GPU `CALayer.shadowPath`) | `0.356 ms` / `0.525 ms` | **2.14%** | 2,807 fps |
| **Live Speaking @ 120 fps** (ProMotion) | `0.345 ms` / `0.516 ms` | **4.14%** | 2,899 fps |
| **Live Silence @ 24 fps** (throttled idle glint) | `0.273 ms` / `0.404 ms` | **0.65%** | 3,666 fps |
| **Live Reduce Motion Silence** (display link paused) | `0.000 ms` | **0.00%** | — |

## Honest Weaknesses & App Integration Plan
- **Weaknesses**: (1) Single-level input cannot distinguish vowel timbre from sibilants, so harmonic tilt is synthesized from envelope derivatives until an optional 3-band FFT feed is wired; (2) 120 fps ProMotion speaking uses `4.14%` of one core in Core Graphics—moving the filament stroke to a tiny Metal shader or `CAShapeLayer` would drop 120 fps under `1.5%`; (3) Error strings longer than ~14 characters truncate or widen past `164 pt` and still need `StreamingTranscriptOverlay` or a brief toast for full error details; (4) `NSVisualEffectView` mask scaling is hidden during the 150 ms appear/dismiss scale morph to prevent AppKit mask artifacts, relying on the translucent glass gradient during that brief transition.
- **Integration**: Drop `RecordingBarNeon` sources into `WonderWhisper/` (or link as local SPM package), replace `WaveformOverlayController` instantiation in `WonderWhisperApp.swift`, and map `DictationController.State` + `DictationViewModel.$audioLevel` + `dictationError` + active prompt name into `RecordingBarOverlayController.setState(_:mode:)` and `setAudioLevel(_:)`. Keep `OverlayScreenResolver.activeScreen()` for multi-monitor placement. **Main risk**: ensuring `DictationViewModel`'s 200 ms status polling timer does not overwrite transient `.done`/`.error` flashes before their `~1.2 s` display window finishes (drive terminal states directly from `DictationController` callbacks instead of polling).

## Run Live Interactive Demo
```sh
swift run --package-path Prototypes/RecordingBar-neon -c release RecordingBarDemo --live
```
