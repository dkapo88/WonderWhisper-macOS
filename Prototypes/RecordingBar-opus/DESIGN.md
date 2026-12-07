# Recording bar, Opus take: "the string"

**Prototype for #68. Not for merge.** Live demo (opens the real bar under the menu bar plus a
control window): `swift run -c release --package-path Prototypes/RecordingBar-opus RecordingBarDemo live`

## The idea
The bar holds one taut, luminous string, and your voice plays it: every syllable onset plucks
it, sustained vowels bow it into a swell, and when you stop the dampers close so a pause reads
as stillness. Loudness sets its temperature (pale for a whisper, amber for speech, coral with a
glow for a shout), and a few fading afterimages blur it the way a real vibrating string blurs.
Every other state is told by the same line: it carries a pulse while transcribing, ties itself
into a tick when done, sags red on an error and snaps in two on cancel.

## States (any state can jump to any other; every value is a spring, so nothing pops)
| State | What you see | Size (pt) |
|---|---|---|
| appear | 10 pt bead drops 10 pt from the menu bar, unfurls; string draws out from the centre; controls fade in last | 10×10 → 128×28 |
| listening (silence) | straight string, dim, slow 3.4 s breath | 128×28 |
| speaking | modal string physics driven by the level (onset plucks, bowing, ghosts, glow when loud) | 128×28 |
| + timer (≥10 s) | `0:12` slides in, string shortens 72 → 45 | 128×28 |
| + no-input hint | after 2.5 s with no voice: "No sound from AirPods Pro", clears on speech or after 4 s | ≤ 234×28 (AirPods Pro), ≤ 4 s |
| paused (future; the app has none) | string turns to a dotted line | 128×28 |
| processing | stop button folds away, string tightens, a wave packet runs left to right (1.15 s), blue | 88×28 |
| done | the string bends into a tick (mint), dwells 1.05 s, dismisses | 44×28 |
| error | string sags and turns coral, the bar shakes, message slides out, dismisses after 2.6 s | ~151×28, 2.6 s |
| cancelled | string snaps at the centre, halves curl back and fade, then dismiss | 128×28 → 10 |
| dismiss | content fades, capsule shrinks to the bead, lifts 8 pt and fades | → 10×10 |

**Size:** at rest exactly today's 128 × 28 pt capsule (2× = 256 × 56 px), same place (capsule top
6 pt under the menu bar, centred). Panel 320 × 84 pt (today 220 × 120), transparent and
click-through except the two buttons. Grows only for the hint (234 pt with "AirPods Pro") or an error message, then settles.
Suits the top edge best (it hangs from the menu bar and grows downward/sideways); bottom-centre
works by flipping the drop direction; on a notched display it sits just under the notch.

## Motion
Springs use SwiftUI's (response s, damping fraction). Appear: presence (0.22, 1), drop
(0.5, 0.68), height (0.44, 0.7) +30 ms, string region (0.5, 0.76) +50 ms, buttons (0.5, 0.78) +70 ms,
string draw-out (0.55, 0.8) +120 ms, control fade (0.3, 1) +180 ms. Processing (0.42–0.5, 0.8–0.9).
Tick morph (0.46, 0.62: a small overshoot). Error sag (0.55, 0.5), shake = −230 pt/s kick on
(0.2, 0.2). Snap (0.32, 0.8). Dismiss: fade 0.14 s, shrink (0.36, 1) +40 ms, lift +160 ms, out +200 ms.
String: 6 modes, fundamental 2.9 Hz, inharmonicity 1.5 %·n², ring time 0.62 s while speaking,
0.24 s in silence. Envelope attack 35 ms / release 160 ms; loudness 0.25 s / 0.9 s; onset =
rise > 0.07 between meter readings, at most ~12 per second. Works from the level alone at 10 or 30 Hz.
**Reduce Motion:** no physics, no drop, shake or morph. The line stays straight and brightens and
thickens with the voice. Shapes crossfade, and processing is a slow brightness pulse.

## Colour and material
`.hudWindow` NSVisualEffectView, masked with a cap-inset capsule image (not a layer mask: that
was today's square artefact) + a tint (dark: rgba(19,19,23,.68·.55); light: white .70·.55), top
sheen, 1 pt outer dark hairline + 0.5 pt inner light hairline, two shadows (soft 14 pt blur,
contact 1.5 pt). Reduce Transparency: opaque body. String colours, dark/light: rest white .40 /
black .34; whisper #FFF2E0 / #4D3D33; speech #FFC266 / #ED800F; shout #FF786B / #E34545;
processing #8FADFF / #386BF5; done #70E6A3 / #21A361; error #FF6E6B / #DB3838. The video
renders emulate the material by blurring the wallpaper (r 26 pt, saturation 1.6).

## Extra functions (ideas; built: 1 and 2)
1. **Elapsed time** after 10 s (short dictations stay clean). *Built.*
2. **"No sound from <device>"** after 2.5 s of silence at the start, which catches the wrong mic before you've talked into the void. *Built* (takes the device name as an optional input).
3. Last few words, faded at the left edge, on hover (the Soniox preview exists as a separate overlay).
4. Mode tag: a coloured dot on the stop button for Hermes, Codex or a prompt dictation.
5. Click the string to pause or resume, once the app has a pause.

Cancel (×, also Esc) and stop (■) stay where they are today, with hover discs, press springs,
tooltips and accessibility labels ("Cancel dictation", "Stop and transcribe").

## Performance (measured, M4 Pro, 120 Hz ProMotion, real live view, headless)
`RecordingBarDemo bench` drives the real `RecordingBarView` from a display link, using the same
adaptive rate as live. Medians of 3 runs, taken while the machine was heavily loaded (load
average 42):

| Phase | % of one core @120 Hz | fps | % @60 Hz cap |
|---|---|---|---|
| speaking (phrases, pauses, shout, whisper) | **1.5** | 120 | 1.0–1.3 |
| silence, ring-down (first 1.5 s) | 1.7 | 120 | 0.9–1.1 |
| silence, settled (breathing) | **0.26** | ~16 (adaptive) | 0.2–0.3 |
| processing (steady) | 1.8 | 120 | 1.0–1.1 |
| transition stop → processing (0.8 s) | 3.2 | 113 | 2.1–2.3 |
| done + dismiss (2 s) | 2.5 | 101 | 1.4–1.5 |
| hidden | **0.01** (display link paused) | 0 | 0.02 |

Per-frame work p50 is 0.05 ms (p99 0.35 ms). How: model and physics cost 0.02 ms. The string
is a handful of `CAShapeLayer`s (GPU-rasterised; only the paths change). Shadows are `shadowPath`
layers. The CG layers redraw only when the controls, text or geometry change. My first all-CG
version cost 15 %: the CG stroke, blur and string-formatting work it did every frame was the cost.

## Weaknesses, honestly
- Everything you see in the videos is rendered offscreen with CG through the same renderer, but
  the live glass is a real NSVisualEffectView I could not look at (no on-screen windows allowed).
  The live tint over it is a guess. The first job of integration is to tune it by eye.
- A dark bar on a near-black wallpaper is low contrast by design, like system HUDs. The hairlines carry it.
- At a glance it can read as "a wobbly line", not a string. The ghosts and the pluck-then-ring rhythm carry the idea.
- After 10 s the timer leaves the string only 45 pt. The hint roughly doubles the width for up to 4 s.
- Pause is designed but the app has no pause. No FFT input; level only.
- CPU is app-side only (WindowServer and GPU compositing not included), measured while three other takes were rendering.

## Integration (files, risks)
Copy `Sources/RecordingBar` into the app (or add the package). Replace `WaveformOverlayController`
with `RecordingBarPanel(levels:state:onCancel:onStop:)` in `WonderWhisperApp.swift`.
`DictationViewModel` must publish a `RecordingBarState`: `isRecording` → listening;
`status` Transcribing/Processing/Inserting → processing; back to Idle → done; `dictationError`
→ error; `cancel()` (button and Esc) → cancelled. Today the bar just vanishes on stop, so the
processing, done and error states are new behaviour that needs this mapping, including the Hermes,
Beeper and Codex paths. Pass the input device name from `audioInputSelection`. Risks: status
strings are polled (~5 Hz), so done can lag; the streaming meter is ~10 Hz (fine, tested; 30 Hz
is nicer); multi-screen placement should reuse `OverlayScreenResolver`; `OverlayPalette` becomes
unused.
