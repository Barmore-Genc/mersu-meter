import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: Store
    @State private var drafts: [String: String] = [:]

    var body: some View {
        Form {
            Section("Claude") {
                ClaudeSection(store: store)
            }

            Section("API keys") {
                ForEach(APICatalog.all) { spec in
                    KeyRow(spec: spec, store: store, draft: binding(for: spec.kind))
                }
            }

            Section("Appearance") {
                ColorPicker("Warning color", selection: Binding(
                    get: { Color(nsColor: store.warningColor) },
                    set: { store.warningColor = NSColor($0) }
                ))
                Text("Used when an allowance is nearly gone, or when the current rate would run it out before it resets.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("General") {
                Toggle("Launch at login", isOn: Binding(
                    get: { store.launchAtLoginEnabled },
                    set: { _ in store.toggleLaunchAtLogin() }
                ))
                HStack {
                    Text("Refresh every minute")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open providers.json") { store.openConfig() }
                        .buttonStyle(.link)
                    Button("Reveal data folder") { store.revealData() }
                        .buttonStyle(.link)
                }
            }

            if let banner = store.banner {
                Section {
                    Text(banner)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 560)
    }

    private func binding(for kind: String) -> Binding<String> {
        Binding(
            get: { drafts[kind] ?? "" },
            set: { drafts[kind] = $0 }
        )
    }
}

private struct ClaudeSection: View {
    @ObservedObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(store.signedIn == true ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(status)
                    .font(.system(size: 12))

                Spacer()

                if store.signIn.running {
                    ProgressView()
                        .controlSize(.small)
                    Button("Cancel") { store.signIn.cancel() }
                        .font(.system(size: 11))
                } else if store.signedIn != true {
                    Button("Sign in") { store.signInToClaudeCode() }
                        .font(.system(size: 11))
                }
            }

            if store.signIn.running {
                ForEach(Array(store.signIn.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("If the browser does not come back, run claude auth login in a terminal.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            Divider()

            Text("Reset times come from Claude Code's status line. Start Claude Code with Meter's settings file to send them.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("claude --settings \"$HOME/Library/Application Support/Meter/claude-statusline.json\"")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Copy command") { store.copyClaudeLaunchCommand() }
                    .font(.system(size: 11))
                Button("Copy alias") { store.copyClaudeAlias() }
                    .font(.system(size: 11))
                Spacer()
                if store.statuslineActive {
                    Text("Receiving status line")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var status: String {
        switch store.signedIn {
        case true: return "Signed in to Claude Code"
        case false: return "Not signed in to Claude Code"
        case nil: return store.cliPath == nil ? "Claude Code not found" : "Checking sign-in…"
        }
    }
}

private struct KeyRow: View {
    let spec: APICatalog.Spec
    @ObservedObject var store: Store
    @Binding var draft: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(spec.name)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                if store.hasToken(spec.kind) {
                    Text("Key saved")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Button("Remove") { store.clearToken(kind: spec.kind) }
                        .font(.system(size: 11))
                }
            }

            HStack(spacing: 6) {
                SecureField(spec.keyHint, text: $draft)
                    .textFieldStyle(.roundedBorder)
                Button("Save") { save() }
                    .font(.system(size: 11))
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Text(spec.endpoint)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    private func save() {
        do {
            try store.saveToken(draft, kind: spec.kind)
            draft = ""
        } catch {
            store.report(error)
        }
    }
}
