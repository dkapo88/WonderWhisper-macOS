# Sol recording bar

Speech draws a small copper ribbon from the point where the sound enters on the right. A whisper leaves a fine stroke, stressed syllables raise its crest, and pauses carry the stroke away to the left. In silence, the ribbon settles into a line and a single recording dot.

**Footprint and material.** Sol is 124 × 28 pt (124 × 28 px at 1×, 248 × 56 px at 2×). Today’s bar is 128 × 28 pt (128 × 28 and 256 × 56 px). Keep it top-centre, six points under the menu bar. The horizontal trace also suits bottom-centre. A clipped AppKit popover material sits under an 89% tint, with dark `#2C2A2C` to `#1A191B` or light `#FFFCF7` to `#EFEBE4` and a narrow rim. Dark uses amber `#FFCA87` and light uses copper `#A9401C` for the signal.

| State | Treatment |
| --- | --- |
| Appear / dismiss | The capsule unfolds from 75% width and 4 pt closer to the menu bar, then reverses on exit. |
| Listening / speaking | The still line becomes 430 ms of scrolling level history. The 19 ms attack and 71 ms decay retain syllables, with a 115 ms average to pick out onsets. |
| Paused | The trace gives way to a pause mark and elapsed time freezes. The host supplies this state. |
| Processing | “Finishing” and a short indicator moving across a rail every 920 ms. |
| Done / error / cancelled | A check, alert, or cross pairs with a plain-language label. The host sets the dwell. |

Unit-mass springs (`k = 320`, `c = 28`) retain velocity on interruption and generally settle within 500 ms. Reduce Motion uses a ~160 ms fade, fixed geometry and three levels of ink intensity. Reduce Transparency uses an opaque body.

**Controls and extras.** Cancel and Finish use labelled AppKit buttons with 24 × 28 pt hit areas. The two additions are elapsed capture time and the input-device name on hover or through accessibility help. Other ideas are a language code in the time slot and a short transcript excerpt on hover.

**Offscreen measurement.** On an M4 Pro, five-second release runs gave 59.90 and 119.97 fps at 0.24% and 0.41% of a core for layer updates. Synchronous 2× bitmap painting cost 3.36% and 5.75% at 60.00 and 119.92 fps. Each run met every frame deadline. Silence averaged 0.05% with zero animation frames and a 1 Hz clock. The benchmark excludes WindowServer.

**Integration and trade-offs.** Swap the content in `WaveformOverlayController.swift` and forward its existing `$audioLevel`, `cancel()` and `finish()`. Send session-scoped stages from `DictationViewModel.swift` and `DictationController.swift`. Polled status can skip short stages, and an insertion request only confirms issuance. The 9 pt clock is small at 1×. Offscreen proof approximates the material, so verify live blur, hit testing, VoiceOver and display cadence during integration.

**Live demo**

```sh
swift run --package-path Prototypes/RecordingBar-sol -c release RecordingBarDemo --live
```
