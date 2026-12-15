import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Collapse voice options when disabled. The stop shortcut remains available separately.
struct VoiceSettingsSection: View {
    @ObservedObject var voice: VoiceController
    let canManagePermissions: Bool
    let openPermissions: () -> Void
    @State private var devices: [MicrophoneDevices.Device] = []
    @State private var defaultDeviceName: String?

    private var voiceTitle: String {
        L("common.voice_input")
    }

    private var serviceStatus: String? {
        voice.settings.enabled ? voice.asrProblem : nil
    }

    var body: some View {
        PreferenceGroup {
            PreferenceRow(voiceTitle, icon: "waveform", detail: serviceStatus) {
                PreferenceSwitch(title: voiceTitle, isOn: binding(\.enabled))
                    .help(L("settings.voice.auto_submit_hint"))
            }
            if voice.settings.enabled {
                PreferenceDivider()
                triggerMode
                PreferenceDivider()
                liveCaptions
                PreferenceDivider()
                microphone
            }
        }
        .onAppear { refreshDevices() }
        .onChange(of: voice.settings.enabled) { _, enabled in
            if enabled { refreshDevices() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification),
                   NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
            .receive(on: RunLoop.main)) { _ in refreshDevices() }
    }

    private func refreshDevices() {
        guard voice.settings.enabled else { return }
        voice.refreshPermission()
        devices = MicrophoneDevices.all()
        defaultDeviceName = MicrophonePermission.defaultDeviceName
    }

    private var triggerMode: some View {
        let title = L("settings.voice.activation")
        return PreferenceRow(title, icon: "hand.tap", detail: modeHint) {
            Picker(title, selection: binding(\.mode)) {
                Text(L("settings.voice.hold")).tag(VoiceTriggerMode.hold)
                Text(L("settings.voice.tap")).tag(VoiceTriggerMode.toggle)
                Text(L("settings.voice.auto")).tag(VoiceTriggerMode.auto)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .font(ClientTypography.action.font)
            .controlSize(.large)
            .frame(minWidth: UILanguage.current == .zh ? 165 : 224, idealWidth: 238, maxWidth: 238)
            .help(voice.settings.mode.title)
            .accessibilityHint(voice.settings.mode.title)
        }
    }

    private var modeHint: String {
        switch voice.settings.mode {
        case .hold:
            return L("settings.voice.release_to_finish")
        case .toggle:
            return L("settings.voice.press_again_to_finish")
        case .auto:
            return L("settings.voice.tap_or_hold_the_shortcut")
        }
    }

    private var liveCaptions: some View {
        let title = L("settings.voice.live_captions")
        return PreferenceRow(title, icon: "captions.bubble") {
            PreferenceSwitch(title: title, isOn: binding(\.livePartials))
                .help(L("settings.voice.live_captions_hint"))
        }
    }

    private var microphone: some View {
        let title = L("settings.permissions.microphone")
        let system = L("settings.browser.system_default")
        let offline = L("settings.voice.disconnected")
        let uid = voice.settings.deviceUID
        let selected = devices.first { $0.uid == uid }
        let disconnected = !uid.isEmpty && selected == nil
        let missingDefault = uid.isEmpty && defaultDeviceName == nil && voice.permission == .granted
        let value = uid.isEmpty ? system : selected?.name ?? offline
        let detail: String?
        switch voice.permission {
        case .notDetermined: detail = L("settings.voice.permission_not_granted")
        case .denied: detail = L("settings.voice.microphone_access_denied")
        case .restricted: detail = L("settings.voice.microphone_access_restricted")
        case .granted: detail = missingDefault ? VoiceSourceError.noMicrophone : (uid.isEmpty ? defaultDeviceName : nil)
        }

        return PreferenceRow(title, icon: disconnected || missingDefault ? "mic.slash" : "mic",
                             detail: detail, singleLineDetail: voice.permission == .granted && uid.isEmpty && !missingDefault) {
            HStack(spacing: 10) {
                if voice.permission != .granted {
                    Button(action: openPermissions) {
                        Text(voice.permission == .notDetermined ? L("common.grant") : L("settings.voice.open_settings"))
                            .clientText(.action).fixedSize()
                            .padding(.horizontal, 9).frame(height: 28)
                            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
                            .hoverTint(radius: 7)
                    }
                    .buttonStyle(.plain).disabled(!canManagePermissions)
                    .accessibilityLabel(L("settings.voice.microphone_access"))
                }
                PreferenceMenu(title: title, value: value) {
                    Picker(title, selection: binding(\.deviceUID)) {
                        Text(system).tag("")
                        ForEach(devices, id: \.uid) { Text(verbatim: $0.name).tag($0.uid) }
                        if disconnected { Text(offline).tag(uid).disabled(true) }
                    }
                    .labelsHidden()
                    .pickerStyle(.inline)
                }
                .fixedSize(horizontal: uid.isEmpty, vertical: false)
            }
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<VoiceSettings, T>) -> Binding<T> {
        Binding(get: { voice.settings[keyPath: keyPath] }, set: { value in voice.update { $0[keyPath: keyPath] = value } })
    }
}
