import Foundation
import SwiftUI
import TranslatorCore

struct NearbyRoomView: View {
    @Bindable var session: SessionController
    @Environment(\.dismiss) private var dismiss
    @AppStorage("nearbyDisplayName") private var name = ""
    @State private var title = "Family conversation"
    @State private var selected: DiscoveredRoom?
    @State private var code = ""
    @State private var error: String?
    @State private var confirmingLeave = false
    @State private var copied = false
    @State private var showingTranslationSettings = false
    @State private var showingScanner = false
    @State private var scannedInvitation: RoomInvitation?

    private var nearby: NearbyController { session.nearby }
    private var room: NearbyRoom { nearby.room }
    private var screenInvitation: URL? {
        guard let invitation = nearby.web.invitationURL,
              invitation.path.hasPrefix("/r/") else { return nil }
        var components = URLComponents(url: invitation, resolvingAgainstBaseURL: false)
        components?.path = "/screen/" + invitation.lastPathComponent
        return components?.url
    }

    var body: some View {
        NavigationStack {
            Form {
                if let invitation = session.pendingInvitation { invitationSection(invitation) }
                if room.role.isActive { activeRoom }
                else { setupRoom }
                if let message = error ?? nearby.errorMessage ?? room.notice {
                    Section { Text(message).foregroundStyle(.red) }
                }
                Section {
                    Text("Everyone shares one live transcript. A phone or Mac provides translation using its OpenAI key. Keep that device open. QR invitations work over the internet; room codes work on the same Wi-Fi.")
                    Text("Each phone has its own named microphone and can listen alongside others. Take microphone is an optional fallback that pauses the other devices. A microphone's name does not identify other voices picked up nearby.")
                }
                .font(.footnote)
            }
            .formStyle(.grouped)
            .navigationTitle("Nearby conversation")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog(room.role == .hosting ? "End this room for everyone?" : "Leave this room?",
                                isPresented: $confirmingLeave, titleVisibility: .visible) {
                Button(room.role == .hosting ? "End room" : "Leave room", role: .destructive) {
                    nearby.leave()
                    dismiss()
                }
            }
        }
        .tint(Palette.accent)
        .onDisappear { room.stopBrowsing() }
        .sheet(isPresented: $showingTranslationSettings) { SettingsView(session: session) }
        .sheet(isPresented: $showingScanner, onDismiss: joinScannedInvitation) {
            QRScannerView { scannedInvitation = $0 }
        }
        .onChange(of: room.role) { _, role in
            if role == .joined { session.pendingInvitation = nil }
        }
        #if os(macOS)
        .frame(width: 560, height: 690)
        #endif
    }

    @ViewBuilder private var activeRoom: some View {
        if room.role == .hosting {
            Section("Invite people") {
                if let invitation = nearby.web.invitationURL, nearby.web.state == .ready {
                    VStack(spacing: 14) {
                        RoomQRCodeView(url: invitation)
                        Text("Scan with your phone camera. Opens Family Translator if installed, or the website. Guests don't need an API key.")
                            .font(.callout).multilineTextAlignment(.center)
                        ShareLink(item: invitation) { Label("Share invitation", systemImage: "square.and.arrow.up") }
                        if let screenInvitation {
                            ShareLink(item: screenInvitation) { Label("Share big-screen link", systemImage: "display") }
                            Text("Open this link on a laptop or TV browser to read large captions without installing a TV app. You can also cast the laptop's browser tab to a TV.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    Text("Anyone with this invitation can read the conversation and choose to share their microphone. Web audio and captions travel through Cloudflare to this host.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Stop web sharing", role: .destructive) { nearby.stopWebSharing() }
                } else if nearby.web.state == .connecting {
                    HStack { ProgressView(); Text("Preparing the QR invitation…") }
                } else {
                    if let message = nearby.web.errorMessage { Text(message).foregroundStyle(.secondary) }
                    Button("Create web invitation", systemImage: "qrcode") { nearby.startWebSharing() }
                }
            }
        }
        if room.room?.translationProviderRequired == true {
            Section("Translation") {
                if room.isTranslationProvider {
                    Text("This device provides translation for everyone, using your OpenAI key. Keep this app open.")
                    Button("Stop providing translation", role: .destructive) { nearby.stopProvidingTranslation() }
                } else if let provider = room.translationProvider {
                    Text("\(provider.name) provides translation. Keep their app open.")
                } else {
                    Text("The TV is waiting for translation. Start here to translate for everyone using this device's OpenAI key.")
                    Button(session.startButtonTitle) {
                        if session.hasAPIKey { session.start() }
                        else { showingTranslationSettings = true }
                    }
                    .disabled(nearby.state.isRunning)
                }
            }
        }
        Section(room.room?.name ?? "Conversation") {
            if room.role == .hosting, let code = room.code {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Joining in the native app or on Apple TV? Use this code:")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Text(NearbyProtocol.displayCode(code))
                            .font(.system(size: 23, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityLabel("Room code \(NearbyProtocol.displayCode(code))")
                        Spacer()
                        Button(copied ? "Copied" : "Copy") { copyCode(code) }
                    }
                }
            } else {
                Label("Hosted by \(room.room?.host.name ?? "another device")", systemImage: "wifi")
            }
            Text("\(room.participants.count) of \(NearbyProtocol.maximumParticipants) devices connected")
                .foregroundStyle(.secondary)
            if let status = room.discoveryStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            Button {
                if nearby.state.isRunning { nearby.stopMicrophone() }
                else if session.needsTranslationSetup && !session.hasAPIKey { showingTranslationSettings = true }
                else { session.start() }
            } label: {
                Label(nearby.state.isRunning ? "Mute my microphone" : session.startButtonTitle,
                      systemImage: nearby.state.isRunning ? "mic.slash" : "mic")
            }
            Button("Take microphone (pause others)") {
                if nearby.state.isRunning { room.takeMicrophone() }
                else { nearby.startMicrophone(exclusive: true) }
            }
            .disabled(session.state != .idle || session.isDemo || nearby.state == .connecting ||
                      (room.room?.translationProviderRequired == true && room.translationProvider == nil && !session.hasAPIKey))
        }
        Section("Microphones") {
            ForEach(room.participants) { participant in
                HStack {
                    Label(participant.identity.name + (participant.id == room.identity.id ? " (you)" : ""),
                          systemImage: participant.microphone == .live ? "mic.fill" : "mic.slash")
                    Spacer()
                    Text(microphoneTitle(participant.microphone))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        Section {
            Button(room.role == .hosting ? "End room for everyone" : "Leave room", role: .destructive) {
                confirmingLeave = true
            }
        }
    }

    @ViewBuilder private func invitationSection(_ invitation: RoomInvitation) -> some View {
        if !room.role.isActive {
            Section("Conversation invitation") {
                TextField("Your name", text: $name).autocorrectionDisabled()
                Text("Join the shared transcript. Your microphone starts muted; no API key is needed to join.")
                    .font(.callout)
                if room.role == .joining {
                    ProgressView("Joining conversation…")
                    Button("Cancel") { nearby.leave() }
                } else {
                    Button("Join conversation") { nearby.join(invitation: invitation, name: name) }
                        .disabled(!canConnect)
                    Button("Dismiss invitation") { session.pendingInvitation = nil }
                }
            }
        } else {
            Section("Another invitation") {
                Text("Leave the current conversation before joining this invitation.")
                Button("Dismiss invitation") { session.pendingInvitation = nil }
            }
        }
    }

    @ViewBuilder private var setupRoom: some View {
        if session.pendingInvitation == nil {
            Section {
                Button("Scan QR code", systemImage: "qrcode.viewfinder") {
                    scannedInvitation = nil
                    showingScanner = true
                }.disabled(session.state != .idle || session.isDemo || room.role == .joining)
                Text("Point the camera at the host's QR invitation to join without typing its code.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if session.pendingInvitation == nil {
        Section("Your name") {
            TextField("Name shown beside your microphone", text: $name)
                .autocorrectionDisabled()
        }
        }
        if session.state != .idle {
            Section {
                Text("Stop solo listening before hosting or joining a room.")
                Button("Stop listening") { session.stop() }
            }
        }
        if session.pendingInvitation == nil { Section("Host a conversation") {
            TextField("Room name", text: $title)
            Button("Create nearby room", systemImage: "person.2.badge.plus") {
                do {
                    error = nil
                    try nearby.host(name: name, title: title)
                } catch { self.error = error.localizedDescription }
            }
            .disabled(!canConnect || !session.hasAPIKey || room.role == .joining)
            if !session.hasAPIKey {
                Text("Add your OpenAI key in Settings to host. You can join someone else's room without a key.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Section("Join a conversation") {
            if room.role == .joining {
                HStack { ProgressView(); Text("Joining nearby room…") }
                Button("Cancel") { room.leave() }
            } else {
                Button("Find nearby rooms", systemImage: "wifi") {
                    selected = nil
                    error = nil
                    room.browse(name: name)
                }.disabled(!canConnect)
                if room.role == .browsing && room.discovered.isEmpty {
                    HStack { ProgressView(); Text("Looking for a host…") }
                        .font(.caption)
                }
                ForEach(room.discovered) { candidate in
                    Button {
                        selected = candidate
                        code = ""
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(candidate.descriptor.name)
                                Text("Hosted by \(candidate.descriptor.host.name)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selected?.id == candidate.id { Image(systemName: "checkmark.circle.fill") }
                        }
                    }
                }
                if let selected {
                    SecureField("Room code from the host", text: $code)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        #endif
                    Button("Join \(selected.descriptor.name)") {
                        do { error = nil; try room.join(selected, code: code, name: name); code = "" }
                        catch { self.error = error.localizedDescription }
                    }.disabled(!canConnect || code.isEmpty)
                }
            }
        }
        }
    }

    private var canConnect: Bool {
        session.state == .idle && !session.isDemo && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func joinScannedInvitation() {
        guard let invitation = scannedInvitation else { return }
        scannedInvitation = nil
        error = nil
        session.pendingInvitation = invitation
        if canConnect && !room.role.isActive { nearby.join(invitation: invitation, name: name) }
    }

    private func microphoneTitle(_ state: RoomMicrophoneState) -> String {
        switch state {
        case .off: "Muted"
        case .connecting: "Connecting…"
        case .live: "Listening"
        }
    }

    private func copyCode(_ code: String) {
        let value = NearbyProtocol.displayCode(code)
        #if os(iOS)
        UIPasteboard.general.string = value
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
        copied = true
    }
}
