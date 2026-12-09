# WonderWhisper design system

Issue #54. The goal: a native-feeling Mac app with little text and few elements. It uses the
system font, SF Symbols, standard controls and materials, and works in light and dark mode.
Paper page "Redesign Dec 2026" shows the tokens and the key screens as built.

**Exemplar:** Settings → General (`GeneralSettingsPane`). Copy its shape for any new settings
page.

## Rules

1. **Native first.** Use system text styles, SF Symbols, standard controls (`Toggle`, `Picker`,
   `Stepper`, `Menu`), sidebar `List`s and system text colours. No custom fonts and no
   hard-coded sRGB outside `DesignTokens.Palette` and `OverlayPalette`. Light and dark come
   from the palette's paired values; the accent colour is kept off everything but switches.
2. **Text budget.** A row has one title (a few words) and at most one short muted subtitle (one
   line, saying what it does). Longer help goes in an `InfoButton`, never in a footer or a
   second subtitle line. Cut status lines that only say "Ready". Copy is British English with
   no em dashes.
3. **Fewer elements.** Use a few cards per page and one visible primary action per screen.
   Secondary actions go in a `Menu` (`ellipsis.circle`). Rarely used options go behind an
   Advanced disclosure.
4. **One system.** Every value comes from `DesignTokens`, and every surface is built from the
   components below. If something is missing, add it here before making a one-off.
5. **Calm colour.** Use neutral surfaces. Colour carries meaning only: recording, success,
   warning, error, experimental. Selection is a lighter tone of the surface it sits on (in
   light, a slightly darker grey) with semibold text, never the accent. Blue appears only on
   switches that are on; red only for recording and errors.
6. **No behaviour change from restyling.** Moving or hiding a control never changes its
   UserDefaults or Keychain key, and every option stays reachable.

## Tokens (`DesignTokens.swift`)

| Group | Token | Value | Use |
|---|---|---|---|
| Spacing | `xxSmall` / `xSmall` / `small` / `medium` / `large` / `xLarge` | 4 / 8 / 12 / 16 / 24 / 32 | Gaps within a row use 4 to 8, padding inside a card 16, gaps between cards 24 |
| Radius | `control` | 6 | Inline controls |
| | `card` | 10 | Cards, grouped content |
| | `panel` | 16 | Floating windows over other apps (streaming preview, Beeper response panel, live meeting panel) |
| Type | `pageTitle` | `.title2` semibold | One heading per page (meeting title) |
| | `headline` | `.headline` | Section titles |
| | `body` | `.body` | Row titles, body text |
| | `secondary` | `.callout` | The one subtitle line, chips, badges |
| | `caption` | `.caption` | Metadata, timestamps |
| Colour (dark / light) | `sidebarBackground` | #000000 / #F2F1F0 | Sidebar column (main window and Settings) |
| | `windowBackground` | #0A0A0B / #FFFFFF | Page background, Settings forms included |
| | `cardFill` | #121214 / #F5F5F5 | Cards and chips on the window |
| | `separator` | #1F1F22 / #E5E5EA | The one hairline: card edges, row splits |
| | `selection` | #1C1C1F / #E8E8EA | A selected row on the window or a card |
| | `sidebarSelection` | #1C1C1E / #DEDDDB | A selected sidebar row |
| | `sidebarSymbol` | #98989D / #6E6E73 | Unselected sidebar symbols |
| | `primary` on `onPrimary` | #F5F5F7 on #1D1D1F / #1D1D1F on #FFFFFF | The one filled action, default buttons |
| | `controlTint` | #636366 / #1D1D1F | Checkboxes, progress bars, anything else that would take the accent |
| | `outline` | #3A3A3D / #C7C7CC | The edge of an outline button |
| | `command` | system purple | The command mark on Timeline rows |
| | `panelCardFill`, `panelSeparator` | system fills | Cards and hairlines on floating panels (material over other apps) |
| | `recording`, `error` | red | Live recording, failures |
| | `success` | green | Saved, enabled |
| | `warning`, `experimental` | orange | Needs attention, experimental features |
| Width | `settingsWindow` × `settingsWindowHeight` | 840 × 620 | Settings window, sidebar included |
| | `settingsSidebar` | 172 | Settings sidebar column (applied as a minimum width; the column width alone is ignored in the fixed window). The main window sidebar is 208 (`ContentView.Layout.sidebar`) |
| | `settingsContent` | 720 | Readable width for forms and meeting text |

The surfaces step from the sidebar (black in dark) to the window background to cards. The
grouped `Form` draws Settings cards; `CardSurface` draws them everywhere else.

## Components

| Component | File | Use |
|---|---|---|
| `SettingsPage` | `SettingsPage.swift` | Every settings-style page: a grouped `Form` at a readable width |
| `SettingsRow` | `SettingsRow.swift` | Title, optional subtitle, optional info, trailing control |
| `SettingsToggleRow` | `SettingsRow.swift` | The same with a switch |
| `SettingsSectionTitle` | `SettingsSectionTitle.swift` | Form section header with optional info and an accessory (Refresh, Clear) |
| `InfoButton` | `InfoButton.swift` | Longer help in a popover; VoiceOver reads "About <title>" |
| `NumberStepperRow`, `APIKeyRow`, `ModelPickerRow`, `FolderPickerRow` | own files | Numeric, key, model and folder rows |
| `StatusBadge` (and `ExperimentalBadge`) | `StatusBadge.swift`, `ExperimentalBadge.swift` | The only status chip: symbol and colour together |
| `CardSurface` / `.cardSurface()` | `CardSurface.swift` | A card outside a `Form` |
| `SectionHeader` | `CardSurface.swift` | A section title outside a `Form` |
| `PillChip` | `PillChip.swift` | One key fact (key, date, app), optionally a button |
| `NeutralTabBar` | `NeutralTabBar.swift` | Sub-pages of one surface: equal tabs on a quiet track, selection a lighter tone with semibold text, never the accent. `IntegrationsTabBar` (Beeper / MCP server) and Prompt Details use it |
| `CopyButton` | `CopyButton.swift` | A small outline Copy beside a block of text; reads "Copied" with a tick for a moment |
| `EmptyStateView` | `EmptyStateView.swift` | Symbol, short title, at most one line, optional action |
| `SidebarItem` / `.sidebarSurface()` | `SidebarItem.swift` | A row in the main window or Settings sidebar, and the black sidebar list under it |
| `.neutralListSelection()` / `.neutralRowBackground(isSelected:)` | `NeutralSelection.swift` | Neutral selection for any selectable `List`: the list keeps native selection, rows draw the tone |
| `PrimaryButtonStyle` (`.buttonStyle(.primary)`) | `PrimaryButtonStyle.swift` | The one filled action on a screen and the default button of a sheet |
| `OutlineButtonStyle` (`.buttonStyle(.outline)`) | `PrimaryButtonStyle.swift` | A second labelled action beside the filled one (Reprocess beside Copy) |
| `MainHeader` | `MainHeader.swift` | The main window header: page title, search and More as icons, Start Meeting filled |
| `TimelinePage` | `TimelinePage.swift` | Dictations, commands and meetings by day; one entry open at a time |
| `MeetingDetailPage` | `MeetingDetailPage.swift` | One meeting: Back, title and facts, speakers and attendees, Notes / Transcript in the reading column |
| `MeetingStatusLine` | `TimelinePage.swift` | What meetings are doing (recording, loading, an error) above the Meetings page |
| `.iconOnlyLabel(_:)` | `MeetingDetailPage.swift` | Inside `ViewThatFits`, drops a row of labelled actions to icons (title kept for VoiceOver) instead of clipping |
| `MeetingNoteChip` | `MeetingCompanionComponents.swift` | A note the live meeting panel drew on (context cards, Ask answers) |
| `.meetingPanelSurface()` | `MeetingCompanionComponents.swift` | Material on the panel radius with a hairline, for the live meeting panel and toast |

## Layout

- **Settings window:** a sidebar of pages in `SettingsTab.sidebarGroups` (General;
  Transcription, Models, Audio; Meetings, Shortcuts; Integrations, Permissions). The window
  title is the page title. `SettingsRouter.shared.show(_:)` selects a page.
- **Main window:** no title bar band; the traffic lights sit over a 208 wide black sidebar.
  The sidebar holds the Timeline filters (All, Dictations, Commands, Meetings) with counts,
  then "Set up" (Dictation, Command, Vocabulary), with Settings at the bottom and the update
  control at that row's trailing end (a refresh icon, or a filled "Update" capsule when one is
  waiting). Each page has
  one `MainHeader` (52 tall, on the page surface, no divider), a top bar the page scrolls under
  with the system's soft scroll edge blur (macOS 26 and later). Compare Models, meeting detection
  and Settings live in its More menu. The Timeline is a 680 wide column: the first day has a
  large title, the day's counts and the engine with the template picker; later days a smaller
  title over a hairline. Entries show time, three lines of text and one metadata line; the open
  entry is a card with Copy (filled), Reprocess (outline) and a menu for Compare Models,
  Prompt Details and Show Audio; the time opens and closes it. Dictation, Command and Vocabulary are
  `SettingsPage` forms.
- **Pages opened from the Timeline** (a meeting; Compare Models from an entry) replace it and
  start with a Back link (⌘[) naming where it returns: "Meetings" or the day. They use the
  same column, a 28 pt title, one 12 pt facts line, the filled action and an
  `ellipsis.circle` menu on the right.
- **Meetings:** the Meetings page is the Timeline of meetings, with `MeetingStatusLine` above
  it while one records or something failed. The meeting page has the facts line, speaker
  chips, "with" and the attendees, and Notes / Transcript on one row over a hairline, then the
  notes. Export to Obsidian is the filled action; Resume, Regenerate, Copy as Markdown,
  webhooks, Show Audio and Delete are in the menu.
- **Prompt Details:** a 760 × 640 sheet from an entry's menu. The title, the entry's facts as
  `PillChip`s (app, time, models) and a round close button; a metrics strip on a card
  (transcription, processing and total time, words and characters, only those the entry has);
  Prompt / Output / Context / JSON as a `NeutralTabBar` over a hairline; then monospaced text
  blocks on cards, each with a `CopyButton`, or an `EmptyStateView` when there is nothing (no
  prompt was sent, no context captured).
- **Compare Models:** raw text beside the model list (stacked when narrow), Parallel /
  Sequential and Compare at the top right, then one card per result. 812 wide.
- **Floating overlays:** the streaming preview draws from `OverlayPalette` (a dark surface that
  sits over any app). The dictation recording bar (`WonderWhisper/RecordingBar/`) keeps its own
  light and dark palette in `RecordingBarPalette` over system blur. The Beeper response panel and the live meeting panel
  are system material on `Radius.panel` with token type and spacing. The live meeting header
  keeps the title on the controls row when it fits and gives it its own row otherwise, so the
  meeting name is whole at the 300 pt minimum.

## Checking a change

`UIRenderSnapshotTests` (opt-in) renders every Settings page, the Settings window, the main
window pages and sample meetings in light and dark:

```bash
TEST_RUNNER_WW_RENDER_DIR=/path/to/out xcodebuild -project WonderWhisper.xcodeproj \
  -scheme WonderWhisper -destination 'platform=macOS' -skipPackagePluginValidation \
  test -only-testing:WonderWhisperTests/UIRenderSnapshotTests
```

`renderMainWindow` (in the same suite) renders every main-window page at the default
(1100 × 720) and minimum (780 × 500) sizes with made-up history, vocabulary and meetings,
beside the Settings window. `renderPromptDetails` renders each Prompt Details section for a made-up entry and the
empty states for one with no prompt. `renderOverlays` and `LiveMeetingRenderTests` render the floating overlays
and each live meeting tab at its default and minimum sizes, with made-up data and no overlay
controller running.

`WW_RENDER_APPEARANCES=dark` (or `light`) limits the appearances. Every render draws a
borderless window placed far off every display and reads its view directly; nothing is
activated, made key or captured from the screen, so renders have no title bar or traffic
lights. Text in a sidebar uses `Palette` colours rather than vibrant `.primary`, which draws
nothing off screen. Keep output folders out of Git (`ui-audit/` is ignored).

## Still to move onto the system

Nothing in issues #54 and #80.
