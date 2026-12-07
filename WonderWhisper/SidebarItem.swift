import SwiftUI

/// One row of a sidebar (main window or Settings): an SF Symbol and a short label, styled by
/// the sidebar list so selection uses the system accent colour.
struct SidebarItem: View {
  let title: String
  let systemImage: String

  init(_ title: String, systemImage: String) {
    self.title = title
    self.systemImage = systemImage
  }

  var body: some View {
    Label(title, systemImage: systemImage)
  }
}

#Preview {
  List {
    SidebarItem("General", systemImage: "gearshape")
    SidebarItem("Audio", systemImage: "mic")
  }
  .listStyle(.sidebar)
  .frame(width: 200, height: 120)
}
