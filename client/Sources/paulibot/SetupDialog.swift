import AppKit
import SwiftUI

/// Desktop control needs both system permissions. Request microphone access separately for voice input.
struct PermissionSummary: View {
    let access: SystemAccess
    let open: () -> Void

    private var status: String {
        if access.requiresCheck { return PermissionText.unavailable }
        if access.requiresRestart { return PermissionText.restartHint }
        if access != SystemAccess() {
            return L("setup.permission_intro")
        }
        return L("setup.screen_access_and_control_allowed")
    }

    var body: some View {
        Button(action: open) {
            PreferenceRow(PermissionText.title, icon: "lock.shield", detail: status) {
                HStack(spacing: 6) {
                    Text(L("setup.manage"))
                        .clientText(.action)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.primary.opacity(0.8))
                .padding(.horizontal, 7).frame(height: 30)
            }
            .contentShape(Rectangle()).hoverTint(radius: 12)
        }
        .buttonStyle(.plain)
    }
}

extension PermissionText {
    static var title: String {
        L("settings.permissions.section_system")
    }
    static var granted: String {
        L("settings.permissions.status_granted")
    }
    static var later: String {
        L("setup.later")
    }
    static var done: String {
        L("common.done")
    }
}

/// Host this modal in the main window to retain progress behind System Settings and avoid orphaned panels.
struct SetupDialog: View {
    @ObservedObject var model: AppModel
    let panel: SetupPanel
    let access: SystemAccess
    let refresh: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.48 : 0.19)
                .ignoresSafeArea().contentShape(Rectangle())
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 11) {
                    Image(systemName: panel == .approval ? "hand.raised" : "lock.shield")
                        .font(.system(size: 22, weight: .medium)).frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                    Text(panel == .approval ? approvalTitle : PermissionText.title)
                        .clientText(.dialogTitle).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 12)
                ViewThatFits(in: .vertical) {
                    content.fixedSize(horizontal: false, vertical: true)
                    ScrollView { content }
                }
                .padding(.horizontal, 24)
                Divider().padding(.top, 11)
                HStack(spacing: 12) {
                    if panel == .approval { approvalActions } else { accessActions }
                }
                .padding(.horizontal, 24).frame(minHeight: 62)
                .background(.primary.opacity(0.02))
                .layoutPriority(1)
            }
            .frame(maxWidth: 492)
            .background(PreferencesStyle.surface(scheme), in: RoundedRectangle(cornerRadius: 20))
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.15), radius: 28, y: 10)
            .padding(16)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }

    @ViewBuilder private var content: some View {
        if panel == .approval {
            Text(approvalDetail).clientText(.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 10)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                permission(.accessibility, icon: "accessibility",
                           title: L("settings.permissions.accessibility"),
                           detail: L("setup.accessibility_hint"))
                Divider().padding(.leading, 46)
                permission(.screen, icon: "display",
                           title: L("settings.permissions.screen_recording"),
                           detail: L("setup.screen_recording_hint"))
                if let voice = model.voice {
                    Divider().padding(.leading, 46)
                    MicrophoneAccess(voice: voice)
                }
                if Launch.inBundle && Launch.isTranslocated() {
                    SettingsHint(L("setup.move_to_applications", Launch.appDisplayName))
                } else if !Launch.inBundle {
                    SettingsHint(L("setup.terminal_access"))
                }
                if access.requiresRestart { SettingsHint(PermissionText.restartHint).padding(.vertical, 5) }
                if access.requiresCheck { SettingsHint(PermissionText.unavailable).padding(.vertical, 5) }
            }
        }
    }

    private func permission(_ pane: PrivacyPane, icon: String, title: String, detail: String) -> some View {
        AccessRow(icon: icon, title: title, detail: detail, state: access[pane]) {
            model.openPrivacyPane(pane, displayed: access[pane])
        }
    }

    @ViewBuilder private var accessActions: some View {
        Button(action: refresh) {
            Label(PermissionText.recheck, systemImage: "arrow.clockwise").clientText(.action)
                .foregroundStyle(.secondary).padding(.vertical, 7).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        Spacer(minLength: 2)
        Button(panel == .permissions ? PermissionText.later : PermissionText.done) { model.dismissSetupPanel() }
            .buttonStyle(.plain).clientText(.button)
            .padding(.horizontal, 9).frame(height: 30).hoverTint()
            .keyboardShortcut(.cancelAction)
        if access.requiresRestart {
            Button(PermissionText.restart) { Launch.relaunch() }
                .buttonStyle(SettingsPrimaryButton()).disabled(model.busy)
        }
    }

    private var approvalTitle: String {
        L("setup.allow_all_actions_is_on")
    }

    private var approvalDetail: String {
        L("setup.allow_all_hint")
    }

    @ViewBuilder private var approvalActions: some View {
        Button(L("common.open_settings")) {
            model.acknowledgeApproval(openSettings: true)
        }.buttonStyle(.plain).clientText(.button)
        Spacer()
        Button(L("common.got_it")) {
            model.acknowledgeApproval(openSettings: false)
        }.buttonStyle(SettingsPrimaryButton())
    }
}

private struct AccessRow: View {
    let icon: String
    let title: String
    let detail: String
    let state: AccessState
    var restricted = false
    let open: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium))
                .frame(width: 34, height: 34)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).clientText(.button).lineLimit(1).minimumScaleFactor(0.93)
                Text(detail).clientText(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Group {
                if restricted {
                    Image(systemName: "lock").foregroundStyle(.secondary)
                } else if state == .granted {
                    Button(action: open) {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            Text(PermissionText.granted).foregroundStyle(.secondary)
                        }
                        .clientText(.action).padding(.vertical, 7).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title + " · " + PermissionText.granted)
                } else if state == .denied {
                    Button(PermissionText.grant, action: open)
                        .buttonStyle(SettingsPrimaryButton()).controlSize(.small)
                        .accessibilityLabel(title + " · " + PermissionText.grant)
                } else if let label = state.label {
                    Text(label).clientText(.action).foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
        .padding(.vertical, 12)
        .frame(minHeight: 68)
    }
}

private struct MicrophoneAccess: View {
    @ObservedObject var voice: VoiceController

    var body: some View {
        AccessRow(icon: "mic", title: L("settings.permissions.microphone"),
                  detail: detail, state: voice.permission == .granted ? .granted : .denied,
                  restricted: voice.permission == .restricted) {
            voice.requestPermission()
        }
    }

    private var detail: String {
        switch voice.permission {
        case .restricted:
            return L("setup.microphone_restricted")
        case .granted where MicrophonePermission.defaultDeviceName == nil:
            return L("setup.no_microphone_detected")
        default:
            return L("setup.only_needed_for_voice_input")
        }
    }
}
