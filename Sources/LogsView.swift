import AppKit
import SwiftUI

struct LogsView: View {
    @State private var text = Log.recentText()
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView([.vertical, .horizontal]) {
                Text(text)
                    .font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }

            Divider()

            HStack(spacing: 10) {
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }

                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL])
                }

                Spacer()
            }
            .padding(10)
        }
        .frame(minWidth: 620, minHeight: 420)
        .task {
            while !Task.isCancelled {
                text = Log.recentText()
                copied = false
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
