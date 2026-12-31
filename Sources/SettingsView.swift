import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: Store
    @State private var drafts: [String: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    block("Claude Code") {
                        ClaudeSection(store: store)
                    }

                    ForEach(APICatalog.all) { spec in
                        block(spec.name) {
                            KeyRow(spec: spec, store: store, draft: binding(for: spec.kind))
                        }
                    }

                    if store.states.count > 1 {
                        block("Menu bar") {
                            MenuBarList(store: store)
                            Text("Drag or use the arrows to reorder. X hides a source from the menu bar, and + brings it back.")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    block("Alerts") {
                        AlertsSection(store: store)
                    }

                    block("Appearance") {
                        ColorPicker("Warning color", selection: Binding(
                            get: { Color(nsColor: store.warningColor) },
                            set: { store.warningColor = NSColor($0) }
                        ))
                    }

                    block("General") {
                        Toggle("Launch at login", isOn: Binding(
                            get: { store.launchAtLoginEnabled },
                            set: { _ in store.toggleLaunchAtLogin() }
                        ))
                        .onAppear { store.refreshLaunchAtLogin() }
                    }

                    block("Command line") {
                        CommandLineSection(store: store)
                    }

                    if let banner = store.banner {
                        Text(banner)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
            }

            Divider()

            HStack(spacing: 12) {
                Text("Meter \(version)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Check for Updates") {
                    Updater.shared.checkForUpdates()
                }
                .font(.system(size: 11))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(width: 460, height: 580)
    }

    private var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    private func block<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.06))
            )
        }
    }

    private func binding(for kind: String) -> Binding<String> {
        Binding(
            get: { drafts[kind] ?? "" },
            set: { drafts[kind] = $0 }
        )
    }
}

private struct MenuBarList: View {
    @ObservedObject var store: Store

    var body: some View {
        let rows = store.menuBarRows
        List {
            ForEach(rows) { row in
                switch row {
                case .provider(let id, let name, let shown):
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        Text(name)
                            .font(.system(size: 12))
                            .foregroundStyle(shown ? .primary : .secondary)
                        Spacer(minLength: 2)
                        moveButton(id: id, name: name, by: -1, symbol: "chevron.up", verb: "up")
                        moveButton(id: id, name: name, by: 1, symbol: "chevron.down", verb: "down")
                        visibilityButton(id: id, name: name, shown: shown)
                    }
                    .frame(height: 24)
                    .listRowInsets(EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2))
                    .listRowSeparator(.hidden)
                case .divider:
                    Divider()
                        .moveDisabled(true)
                        .frame(height: 12)
                        .listRowInsets(EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2))
                        .listRowSeparator(.hidden)
                }
            }
            .onMove { source, destination in
                store.moveMenuBarRows(from: source, to: destination)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.zero, for: .scrollContent)
        .scrollDisabled(true)
        .environment(\.defaultMinListRowHeight, 24)
        .frame(height: height(of: rows))
        .padding(.bottom, 4)
    }

    private func moveButton(id: String, name: String, by offset: Int, symbol: String, verb: String) -> some View {
        Button {
            store.moveMenuBarProvider(id, by: offset)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!store.canMoveMenuBarProvider(id, by: offset))
        .help("Move \(name) \(verb)")
        .accessibilityLabel("Move \(name) \(verb)")
    }

    private func visibilityButton(id: String, name: String, shown: Bool) -> some View {
        Button {
            if shown {
                store.hideMenuBarProvider(id)
            } else {
                store.showMenuBarProvider(id)
            }
        } label: {
            Image(systemName: shown ? "xmark" : "plus")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(shown && !store.canHideMenuBarProvider(id))
        .help(shown ? "Hide \(name) from the menu bar" : "Show \(name) in the menu bar")
        .accessibilityLabel(shown ? "Hide \(name) from the menu bar" : "Show \(name) in the menu bar")
    }

    /// The list adds its own spacing around each row, so leave room for it and
    /// for the rows to breathe; otherwise the last row runs into the hint below.
    private func height(of rows: [MenuBarRow]) -> CGFloat {
        let providers = rows.filter { !$0.isDivider }.count
        let dividers = rows.count - providers
        return CGFloat(providers) * 26 + CGFloat(dividers) * 14 + 12
    }
}

private struct ClaudeSection: View {
    @ObservedObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Show Claude Code usage", isOn: Binding(
                get: { store.claudeEnabled },
                set: { store.setClaudeEnabled($0) }
            ))
            .onChange(of: store.claudeEnabled) { _, enabled in
                if !enabled { store.signIn.cancel() }
            }

            if store.claudeEnabled {
                signedInRow
                signInProgress
                signInHint
            } else {
                Text("Meter never looks for Claude Code or asks it for usage while this is off.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private var signedInRow: some View {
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
    }

    @ViewBuilder
    private var signInProgress: some View {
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
    }

    @ViewBuilder
    private var signInHint: some View {
        if store.signedIn != true {
            Text("This just helps you log into Claude Code CLI. You can also log in via terminal yourself.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: String {
        switch store.signedIn {
        case true: return "Signed in to Claude Code"
        case false: return "Not signed in to Claude Code"
        case nil: return store.cliPath == nil ? "Claude Code not found" : "Checking sign-in…"
        }
    }
}

private struct CommandLineSection: View {
    @ObservedObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(store.cliInstall.path != nil ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(store.cliInstall.path ?? "Not installed")
                Spacer(minLength: 4)
                if store.cliInstall.path != nil {
                    Button("Remove") { store.removeCLI() }
                        .font(.system(size: 11))
                        .disabled(!store.cliInstall.managed)
                    Button("Reinstall") { store.installCLI() }
                        .font(.system(size: 11))
                } else {
                    Button("Install") { store.installCLI() }
                        .font(.system(size: 11))
                }
            }

            Text("Install the mersu-meter command to read limits and remaining credits from Terminal or hand them to an AI agent. Try mersu-meter, mersu-meter claude or mersu-meter --json.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let path = store.cliInstall.path, !store.cliInstall.inPath {
                Text("\(URL(fileURLWithPath: path).deletingLastPathComponent().path) is not in your shell's PATH. Add it to run mersu-meter by name.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .onAppear { store.refreshCLIInstall() }
    }

    private var statusText: String {
        guard let path = store.cliInstall.path else { return "Not installed" }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let shown = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        return "Installed at \(shown)"
    }
}

private struct AlertsSection: View {
    @ObservedObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("A window turns red at 90% used, or when the current rate would run the allowance out before it resets. Alerts fire when a window turns red.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Notification", isOn: Binding(
                get: { store.alertConfig.notification },
                set: { on in
                    store.updateAlerts { $0.notification = on }
                    if on { store.requestNotificationAccess() }
                }
            ))
            .onAppear {
                store.refreshNotificationAccess()
                if store.alertConfig.notification, !store.notificationsAllowed, !store.notificationsDenied {
                    store.requestNotificationAccess()
                }
            }

            if store.alertConfig.notification, store.notificationsDenied {
                Text("Notifications are turned off for Mersu Meter. Allow them in System Settings > Notifications.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Popup", isOn: Binding(
                get: { store.alertConfig.popup },
                set: { on in store.updateAlerts { $0.popup = on } }
            ))

            Toggle("Warning mark in the menu bar", isOn: Binding(
                get: { store.alertConfig.menuBarMark },
                set: { on in store.updateAlerts { $0.menuBarMark = on } }
            ))

            VStack(alignment: .leading, spacing: 4) {
                Text("Shell command")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("say \"$METER_ALERT_MESSAGE\"", text: Binding(
                    get: { store.alertConfig.command },
                    set: { text in store.updateAlerts { $0.command = text } }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                Text("Runs once per alerting window with METER_ALERT_PROVIDER, METER_ALERT_WINDOW, METER_ALERT_LABEL, METER_ALERT_USED_PERCENT, METER_ALERT_REASON and METER_ALERT_MESSAGE set, and the alert as JSON on stdin. Leave empty to turn it off.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Text("Remind")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Remind", selection: Binding(
                    get: { store.alertConfig.repeatMinutes },
                    set: { minutes in store.updateAlerts { $0.repeatMinutes = max(0, minutes) } }
                )) {
                    ForEach(repeatOptions, id: \.minutes) { option in
                        Text(option.label).tag(option.minutes)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 190)
            }

            HStack(spacing: 8) {
                Button("Test") { store.sendTestAlert() }
                    .font(.system(size: 11))
                    .disabled(!store.alertConfig.anyChannel)
                Text("Sends a made-up alert through every channel that is on.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("The mersu-meter command changes and tests these too: mersu-meter alert --help.")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    private var repeatOptions: [(minutes: Double, label: String)] {
        var options: [(minutes: Double, label: String)] = [
            (0, "Once"),
            (15, "Every 15 minutes"),
            (30, "Every 30 minutes"),
            (60, "Every hour"),
            (120, "Every 2 hours"),
            (240, "Every 4 hours"),
            (480, "Every 8 hours"),
            (720, "Every 12 hours"),
            (1440, "Every day"),
        ]
        let current = store.alertConfig.repeatMinutes
        if !options.contains(where: { $0.minutes == current }) {
            options.append((current, repeatLabel(current)))
            options.sort { $0.minutes < $1.minutes }
        }
        return options
    }

    private func repeatLabel(_ minutes: Double) -> String {
        if minutes <= 0 { return "Once" }
        if minutes < 60 { return "Every \(shortText(minutes, places: 1)) minutes" }
        if minutes < 1440 { return "Every \(shortText(minutes / 60, places: 1)) hours" }
        return "Every \(shortText(minutes / 1440, places: 1)) days"
    }
}

private struct KeyRow: View {
    let spec: APICatalog.Spec
    @ObservedObject var store: Store
    @Binding var draft: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                SecureField(spec.placeholder, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Save", action: save)
                    .font(.system(size: 11))
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                if store.hasToken(spec.kind) {
                    Button("Remove") { store.clearToken(kind: spec.kind) }
                        .font(.system(size: 11))
                }
            }

            if let help = spec.help {
                Text(help)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
