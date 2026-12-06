import AppKit
import SwiftUI

/// The "Permissions" settings pane: screen recording, accessibility and launch at login
/// in one place, with live status, request, jump and toggle actions.
struct PermissionsSettingsView: View {
    @ObservedObject var status: PermissionStatus
    @ObservedObject var actions: SettingsActions
    @ObservedObject private var localization = Localization.shared
    private var english: Bool { localization.english }
    private func text(_ chinese: String, _ englishText: String) -> String { english ? englishText : chinese }

    var body: some View {
        Form {
            Section {
                row(.screenRecording)
                row(.accessibility)
            } header: {
                HStack {
                    Text(text("系统权限", "System Permissions"))
                    Spacer()
                    Button {
                        status.refresh()
                        actions.refreshLoginStatus()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(text("刷新状态", "Refresh Status"))
                    .accessibilityLabel(text("刷新状态", "Refresh Status"))
                }
            }
            Section(text("启动", "Startup")) {
                loginRow
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            MainActor.assumeIsolated { actions.refreshLoginStatus() }
        }
    }

    private var loginRow: some View {
        LoginItemRow(
            symbol: PermissionKind.loginItem.symbol,
            title: PermissionKind.loginItem.title(english: english),
            enabled: actions.loginEnabled,
            requiresApproval: actions.loginRequiresApproval,
            setEnabled: { actions.setLoginEnabled($0) }
        )
    }

    private func row(_ kind: PermissionKind) -> some View {
        let granted = kind == .screenRecording ? status.screenRecordingGranted : status.accessibilityGranted
        return PermissionRow(symbol: kind.symbol, title: kind.title(english: english), granted: granted, verticalPadding: 2) {
            if !granted {
                Button(text("前往授权", "Grant Access")) {
                    if kind == .screenRecording { status.requestScreenRecording() } else { status.requestAccessibility() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                Button(text("系统设置", "System Settings")) {
                    if kind == .screenRecording { status.openScreenRecordingSettings() } else { status.openAccessibilitySettings() }
                }
                .controlSize(.small)
            }
        }
    }
}
