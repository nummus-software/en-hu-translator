import AVFoundation
import Combine
import Foundation
import Observation
import TranslatorCore

@MainActor @Observable
final class NearbyController {
    let room = NearbyRoom()
    let web = WebRoomBridge()
    private(set) var state: ListeningState = .idle
    private(set) var microphoneLevel: Float = 0
    private(set) var sessionStartedAt: Date?
    var errorMessage: String?

    @ObservationIgnored private let audio = AudioCapture()
    @ObservationIgnored private let awake = AwakeKeeper()
    @ObservationIgnored private var transcribers: [UUID: RoomTranscriber] = [:]
    @ObservationIgnored private var hostKey: String?
    @ObservationIgnored private var roomStartedAt = Date.now
    @ObservationIgnored private var audioTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var captureID = UUID()
    @ObservationIgnored private var wantsMicrophone = false
    @ObservationIgnored private var webTask: Task<Void, Never>?
    @ObservationIgnored private var observers: Set<AnyCancellable> = []

    init() {
        room.onMicrophoneRequest = { [weak self] identity, enabled in self?.hostMicrophone(identity, enabled: enabled) }
        room.onMicrophoneReady = { [weak self] streamID in self?.startCapture(streamID: streamID) }
        room.onMicrophoneStopped = { [weak self] message in
            let wasWanted = self?.wantsMicrophone == true
            self?.wantsMicrophone = false
            self?.stopCapture()
            self?.state = .idle
            if wasWanted, let message { self?.errorMessage = message }
        }
        room.onAudio = { [weak self] participantID, streamID, samples in
            guard let transcriber = self?.transcribers[participantID] else { throw NearbyError.microphoneNotReady }
            try await transcriber.send(samples, streamID: streamID)
        }
        room.onMemberLeft = { [weak self] id in self?.transcribers.removeValue(forKey: id)?.stop() }
        room.onJoined = { [weak self] in self?.awake.setEnabled(true) }
        room.onTranslationProviderChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled { self.roomStartedAt = self.room.room?.startedAt ?? .now }
            else {
                for transcriber in self.transcribers.values { transcriber.stop() }
                self.transcribers.removeAll()
                if self.room.role != .hosting { self.hostKey = nil }
            }
        }
        room.onLeft = { [weak self] in self?.cleanUp() }
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange, object: audio.engine)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.state == .listening else { return }
                    self.stopMicrophone()
                    self.errorMessage = AudioCaptureError.microphoneChanged.localizedDescription
                }
            }.store(in: &observers)
        #if os(iOS)
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.state == .listening else { return }
                    self.stopMicrophone()
                    self.errorMessage = "The microphone was interrupted. Tap Start listening to resume."
                }
            }.store(in: &observers)
        #endif
    }

    func host(name: String, title: String) throws {
        let key = try APIKeyStore().load()
        guard !key.isEmpty else { throw ConnectionFailure.authentication }
        try room.host(name: name, roomName: title)
        hostKey = key
        roomStartedAt = .now
        errorMessage = nil
        awake.setEnabled(true)
        startWebSharing()
    }

    func startWebSharing() {
        guard room.role == .hosting else { return }
        webTask?.cancel()
        webTask = Task { [weak self] in
            guard let self else { return }
            await self.web.start(room: self.room)
        }
    }

    func stopWebSharing() {
        webTask?.cancel()
        webTask = nil
        web.stop()
    }

    func join(invitation: RoomInvitation, name: String) {
        errorMessage = nil
        room.join(invitation: invitation, name: name)
    }

    func provideTranslation() {
        do {
            let key = try APIKeyStore().load()
            guard !key.isEmpty else { throw ConnectionFailure.authentication }
            hostKey = key
            room.provideTranslation(true)
        } catch { errorMessage = error.localizedDescription }
    }

    func stopProvidingTranslation() { room.provideTranslation(false) }

    #if DEBUG
    /// A labelled fixture room for checking QR codes and browser rendering.
    /// It never opens a microphone or an OpenAI connection.
    func startDemoRoom() {
        do {
            try room.host(name: "TEST host", roomName: "TEST — QR verification")
            room.onMicrophoneRequest = { [weak self] identity, _ in
                self?.room.setMicrophone(identity.id, state: .off, message: "This test room shares sample captions only.")
            }
            let origin = TranscriptOrigin(participantID: room.identity.id, name: "TEST captions", streamID: UUID())
            room.publish(.init(id: "demo-en", source: .translation, text: "TEST: Welcome! Everyone can read the conversation here.", startMilliseconds: 0, endMilliseconds: 1000, origin: origin))
            room.publish(.init(id: "demo-hu", source: .translation, text: "TESZT: Üdvözlünk! Itt mindenki olvashatja a beszélgetést.", startMilliseconds: 4000, endMilliseconds: 5000, origin: origin))
            startWebSharing()
        } catch { errorMessage = error.localizedDescription }
    }
    #endif

    func startMicrophone(exclusive: Bool = false) {
        guard room.role.isActive, !wantsMicrophone else { return }
        wantsMicrophone = true
        state = .connecting
        errorMessage = nil
        let token = UUID()
        captureID = token
        permissionTask = Task { [weak self] in
            let permitted = await AudioCapture.requestPermission()
            guard let self, self.captureID == token, self.wantsMicrophone, self.room.role.isActive else { return }
            guard permitted else {
                self.wantsMicrophone = false
                self.state = .idle
                self.errorMessage = AudioCaptureError.permissionDenied.localizedDescription
                return
            }
            do {
                if self.room.room?.translationProviderRequired == true && self.room.translationProvider == nil {
                    let key = try APIKeyStore().load()
                    guard !key.isEmpty else { throw NearbyError.translationRequired }
                    self.hostKey = key
                }
                try await self.room.startSharedMicrophone(canProvideTranslation: self.hostKey != nil, exclusive: exclusive)
            } catch {
                guard self.captureID == token, self.wantsMicrophone, !Task.isCancelled else { return }
                self.wantsMicrophone = false
                self.state = .idle
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func stopMicrophone() {
        wantsMicrophone = false
        permissionTask?.cancel()
        stopCapture()
        state = .idle
        room.requestMicrophone(false)
    }

    func leave(message: String? = nil) { room.leave(message: message) }

    private func hostMicrophone(_ identity: RoomIdentity, enabled: Bool) {
        guard room.role == .hosting || room.isTranslationProvider else { return }
        if !enabled {
            transcribers.removeValue(forKey: identity.id)?.stop()
            room.setMicrophone(identity.id, state: .off)
            return
        }
        guard transcribers[identity.id] == nil, let key = hostKey else { return }
        room.setMicrophone(identity.id, state: .connecting)
        let transcriber = RoomTranscriber(participant: identity, roomStartedAt: roomStartedAt)
        let streamID = transcriber.streamID
        transcribers[identity.id] = transcriber
        transcriber.onReady = { [weak self] in
            guard let self, self.transcribers[identity.id]?.streamID == streamID else { return }
            self.room.setMicrophone(identity.id, state: .live, streamID: streamID)
        }
        transcriber.onCaption = { [weak self] fragment in self?.room.publish(fragment) }
        transcriber.onFailure = { [weak self] message in
            guard let self, self.transcribers[identity.id]?.streamID == streamID else { return }
            self.transcribers.removeValue(forKey: identity.id)?.stop()
            self.room.setMicrophone(identity.id, state: .off, message: message)
            if identity.id != self.room.identity.id { self.errorMessage = "\(identity.name)'s microphone: \(message)" }
        }
        transcriber.start(apiKey: key)
    }

    private func startCapture(streamID: UUID) {
        guard wantsMicrophone, room.role.isActive else { room.requestMicrophone(false); return }
        stopCapture()
        let token = UUID()
        captureID = token
        do {
            let chunks = try audio.start()
            state = .listening
            sessionStartedAt = .now
            audioTask = Task { [weak self] in
                do {
                    for try await chunk in chunks {
                        guard let self, !Task.isCancelled, self.captureID == token else { return }
                        self.microphoneLevel = chunk.level
                        if self.room.role == .hosting {
                            guard let transcriber = self.transcribers[self.room.identity.id] else { throw NearbyError.microphoneNotReady }
                            try await transcriber.send(chunk.samples, streamID: streamID)
                        } else {
                            try await self.room.sendAudio(chunk.samples, streamID: streamID)
                        }
                    }
                } catch {
                    guard let self, !Task.isCancelled, self.captureID == token else { return }
                    self.stopMicrophone()
                    self.errorMessage = error.localizedDescription
                }
            }
        } catch {
            stopMicrophone()
            errorMessage = error.localizedDescription
        }
    }

    private func stopCapture() {
        captureID = UUID()
        audioTask?.cancel()
        audioTask = nil
        audio.stop()
        microphoneLevel = 0
        sessionStartedAt = nil
    }

    private func cleanUp() {
        stopWebSharing()
        wantsMicrophone = false
        permissionTask?.cancel()
        stopCapture()
        state = .idle
        for transcriber in transcribers.values { transcriber.stop() }
        transcribers.removeAll()
        hostKey = nil
        awake.setEnabled(false)
    }
}
