# Recording bar: the scribe

Prototype for issue #68. Not for merge. Nothing here touches the app's sources.

## The idea

Dictation turns a voice into writing, so the bar shows exactly that: a pen whose handwriting is
driven by your voice. Loudness sets the height and weight of the strokes, pace sets the speed, a
hard syllable throws a tall ascender, and a pause lifts the pen and leaves a word gap, so the
line has the rhythm of what you said. When you stop, the scrawl is pressed flat into set type
with a caret while it is transcribed, then signs off with a tick.

The letters are not real words. They come from the oscillation model of handwriting (a steady
drift plus a vertical and a horizontal oscillation); each "letter" is only a height and a loop
width, picked by a seeded generator and biased by syllable onsets.

## States

| App state | What the bar does | Enter |
|---|---|---|
| appear | A 28 pt dot drops from the menu bar, then unfurls to 120 pt; the clock fades in last | spring 0.40 / 0.66, width 0.46 / 0.74 after 0.11 s |
| listening | Nib rests on a dotted writing line and breathes (3.4 s); old ink dims to 60% after 1.4 s | derived from level |
| speaking | Nib writes; paper scrolls left at 20 to 34 pt/s; fresh ink is hot and cools along the line | gate opens at level 0.05 |
| transcribing | Pill narrows to 92 pt; ink flattens and breaks into word dashes; nib becomes a blinking caret; a shimmer sweeps every 1.25 s | flatten 0.40 / 0.62 |
| done | Narrows to 44 pt, tick draws itself, border turns green, leaves after 0.95 s | tick 0.36 / 0.9, pop 0.34 / 0.5 |
| error | "!" and red border, one damped shake; with a message it grows to fit (max 240 pt) and stays 2.8 s | shake 0.17 / 0.22 |
| cancelled | Ink greys and is wiped from the nib backwards, then dismiss | wipe 0.36 / 1.0 |
| dismiss | Shrinks to 55%, rises 12 pt, fades | 0.40 / 0.66 |

Springs are written as response (s) / damping fraction. Every animated value is a spring whose
target is a pure function of the state, so any state can interrupt any other mid-flight; a test
walks all 42 pairs at four delays and fails on any step the motion under way does not explain.
The app has no pause or mute, so that state is not designed.

## Sizes

Today: 128 x 28 pt (256 x 56 px at 2x). This take: **120 x 28 pt** while recording (240 x 56 px),
92 x 28 transcribing, 44 x 28 done. It is wider than today only for an error with a message.
Same place as today: top centre, 6 pt under the menu bar. It would also work bottom centre
(flip the drop direction); it does not suit a side edge, since handwriting needs width.

## Colour and material

Dark is light-writing on smoked glass, light is ink on paper; it follows the system appearance.
Ink reuses the app's signal ramp: dark runs pale gold, amber, orange, coral away from the nib;
light runs vermilion drying to blue-black. Set type is neutral (white or near-black), success
green, error red. The pill is `NSVisualEffectView` (`hudWindow` dark, `popover` light, capsule
`maskImage`) under a 40% tint, a 1 px hairline and a two-layer shadow with the pill's own shape
knocked out. Reduce Transparency swaps in an opaque fill. Reduce Motion removes scale, travel,
shake, the handwriting and the shimmer: a still line follows the level and states cross-fade.
Cancel and Finish are labelled accessibility buttons for the whole recording, hovered or not.

## Extra functions

Built: (1) **elapsed time**, sharing a baseline with the handwriting; (2) **no-audio hint**, a
mic-slash glyph that replaces the clock after 4 s of dead input and clears on the first sound.
Also changed: Cancel and Finish are revealed on hover instead of always shown, which is what
frees the room for the ink (`controlsAlwaysVisible` restores them).
Not built: (3) ink colour per mode (dictation, command, agent); (4) the last few transcribed
words replacing the scrawl as they arrive from a streaming engine; (5) an input device glyph
for the first second when the microphone is not the default.

## Measured performance

`RecordingBarDemo bench`, M4 Pro, no window, other heavy jobs running. Percent of one core.

| Phase | 60 Hz | 120 Hz |
|---|---|---|
| Speaking, app-side work (model, paths, layer updates) | 0.9% (0.14 ms/frame) | 1.3% (0.11 ms/frame) |
| Transcribing, app-side work | 0.6% | 0.9% |
| Speaking, plus rasterising every frame in-process (upper bound) | 6.5% | 9.8% |
| Listening in silence | 0.01%: display link stops 2.6 s after the last sound | same |

Real frame rate on screen is not measured: the brief forbids opening a window. The live demo
shows frames per second and CPU as it runs.

## Weaknesses

- The live window has never been seen. The real blur, hover tracking and display-link pacing are
  built and compile, and the view is exercised in a test, but every image here uses a simulated
  blur (a blurred copy of the wallpaper under the same tint).
- Drawing cost is only bounded, not measured in place. The dark glow blurs a mask every frame.
- Gate and onset thresholds were tuned on synthetic speech, not a microphone.
- It scrolls sideways while you talk, which is more peripheral motion than a meter that pulses
  in place. The scrawl is not words, and some people will read that as a gimmick.
- At 1x the loops of the letters fill in: it reads as a line of scrawl, not letters.
- Hover-to-reveal hides the controls from anyone who does not know they are there.
- Light glass over a very dark wallpaper is grey rather than white.

## Integration

- Add `Sources/RecordingBar` to the app (local package or copied into the target).
- `WaveformOverlayController.swift`: keep the panel and `OverlayScreenResolver` placement, replace
  `PillContainerView` and `WaveformView` with `RecordingBarView` (or use `RecordingBarOverlay`).
  `$audioLevel` goes to `setLevel`, `onCancel` and `onFinish` are unchanged.
- `DictationViewModel.swift`: the overlay only gets `isRecording` today. It needs the outcome
  too: map `DictationController.State` (recording, transcribing, processing, inserting, error)
  and `cancel()` to `RecordingBarState`, and keep the panel up until the bar reports hidden.
- `OverlayPalette.swift`: move this palette's sRGB values there. `AudioVisualizerSensitivity`
  and its test go away. Check `StreamingTranscriptOverlay` still clears the bar.
- Risks: the panel now outlives recording, so its click-through must hold while transcribing;
  the old code avoided `NSVisualEffectView` after a square-artefact bug (the opaque material is
  the fallback); app error strings are long and need short titles.

## Run it

```
cd Prototypes/RecordingBar-fable
swift run -c release RecordingBarDemo            # live window, synthetic audio, no microphone
swift run -c release RecordingBarDemo render --out ../../ui-audit/recording-bar-fable all
swift run -c release RecordingBarDemo bench
swift test
```
