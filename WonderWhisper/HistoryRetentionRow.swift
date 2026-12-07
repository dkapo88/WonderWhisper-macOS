import SwiftUI

/// Settings → General: how many dictations to keep in History.
struct HistoryRetentionRow: View {
  @ObservedObject var history: HistoryStore

  var body: some View {
    NumberStepperRow(
      title: "Keep history",
      subtitle: "Older dictations are deleted.",
      value: Binding(
        get: { Double(history.maxEntries) },
        set: { history.maxEntries = Int($0) }
      ),
      range: 1...1000,
      step: 10,
      unit: history.maxEntries == 1 ? "entry" : "entries"
    )
  }
}
