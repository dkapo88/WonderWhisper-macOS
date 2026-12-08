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

  @Test func fencedCodeAndTablesKeepTheFullMarkdownView() {
    #expect(MeetingNotesText.needsFullMarkdown("Run this:\n```sh\n# Keep Case\n  echo hi\n```"))
    #expect(MeetingNotesText.needsFullMarkdown("| A | B |\n|---|---|\n| 1 | 2 |"))
    #expect(!MeetingNotesText.needsFullMarkdown("## Decisions\n- Ship the sidebar first."))
  }

  @Test func onlyHashesAndASpaceMakeAHeading() {
    #expect(MeetingNotesText.blocks("#follow-up with Priya\n#129 is ready\n### Next") == [
      .paragraph("#follow-up with Priya"),
      .paragraph("#129 is ready"),
      .heading("Next")
    ])
  }

  @Test func blankNotesMakeNoBlocks() {
    #expect(MeetingNotesText.blocks("\n  \n").isEmpty)
  }
}
