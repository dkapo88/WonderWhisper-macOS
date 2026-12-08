import Foundation
import Testing
@testable import WonderWhisper

struct MeetingNotesTextTests {
  @Test func notesSplitIntoHeadingsBulletsAndParagraphs() {
    let notes = """
      ## Decisions

      - Ship the sidebar first.
        - Behind a flag.
      * Keep the old empty states.

      Most of the time went on the **first-run** screens.
      """
    #expect(MeetingNotesText.blocks(notes) == [
      .heading("Decisions"),
      .bullet("Ship the sidebar first.", level: 0),
      .bullet("Behind a flag.", level: 1),
      .bullet("Keep the old empty states.", level: 0),
      .paragraph("Most of the time went on the **first-run** screens.")
    ])
  }

  @Test func blankNotesMakeNoBlocks() {
    #expect(MeetingNotesText.blocks("\n  \n").isEmpty)
  }
}
