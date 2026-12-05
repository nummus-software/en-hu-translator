import Foundation
import Network
import Observation

public enum NearbyRoomRole: Sendable {
    case idle, browsing, joining, hosting, joined
    public var isActive: Bool { self == .hosting || self == .joined }
}

public struct DiscoveredRoom: Identifiable, Sendable {
    public let descriptor: RoomDescriptor
    public let endpoint: NWEndpoint
    public var id: UUID { descriptor.id }
}

/// One host coordinates membership and the transcript. Only authenticated TLS
/// connections can send packets. OpenAI keys never enter this protocol.
@MainActor @Observable
public final class NearbyRoom {
    public private(set) var role: NearbyRoomRole = .idle
    public private(set) var room: RoomDescriptor?
    public private(set) var code: String?
    public private(set) var identity: RoomIdentity
    public private(set) var participants: [RoomParticipant] = []
    public private(set) var discovered: [DiscoveredRoom] = []
    public private(set) var timeline = CaptionTimeline()
    public private(set) var discoveryStatus: String?
    public private(set) var translationProvider: RoomIdentity?
    public var isTranslationProvider: Bool { role == .joined && translationProvider?.id == identity.id }
    public var notice: String?

    @ObservationIgnored public var onMicrophoneRequest: ((RoomIdentity, Bool) -> Void)?
    @ObservationIgnored public var onMicrophoneReady: ((UUID) -> Void)?
    @ObservationIgnored public var onMicrophoneStopped: ((String?) -> Void)?
    @ObservationIgnored public var onAudio: ((UUID, UUID, Data) async throws -> Void)?
    @ObservationIgnored public var onMemberLeft: ((UUID) -> Void)?
    @ObservationIgnored public var onJoined: (() -> Void)?
    @ObservationIgnored public var onLeft: (() -> Void)?
    @ObservationIgnored public var onTranslationProviderChanged: ((Bool) -> Void)?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var peers: [UUID: Peer] = [:]
    @ObservationIgnored private var hostPeer: Peer?
    @ObservationIgnored private var joinTimeout: Task<Void, Never>?
    @ObservationIgnored private var pendingAudio: AudioAcknowledgment?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var history: [RoomTranscriptEvent] = []
    @ObservationIgnored private var historyIDs: Set<String> = []
    @ObservationIgnored private var historyBytes = 0
    @ObservationIgnored private var forwardedAudio: [UUID: ForwardedAudio] = [:]
    @ObservationIgnored private var microphoneOwnerID: UUID?
    @ObservationIgnored private var revokedMicrophones: Set<UUID> = []
    @ObservationIgnored private let queue = DispatchQueue(label: "uk.co.familytranslator.nearby.discovery")

    private final class Peer {
        let connection: any RoomChannel
        var identity: RoomIdentity?
        var receivingAudio = false
        var deadline: Task<Void, Never>?
        init(_ connection: any RoomChannel) { self.connection = connection }
    }

    private struct AudioAcknowledgment {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        let timeout: Task<Void, Never>
    }

    private struct ForwardedAudio {
        let peerID: UUID
        let participantID: UUID
        let timeout: Task<Void, Never>
    }

    public init(identity: RoomIdentity = RoomIdentity(name: "Me")) { self.identity = identity }

    /// Exposed for diagnostics and loopback integration tests; discovery uses Bonjour.
    public var listeningPort: UInt16? {
        guard let listener, listener.state == .ready, let port = listener.port?.rawValue, port != 0 else { return nil }
        return port
    }

    public func host(name: String, roomName: String = "Family conversation", advertise: Bool = true, translationProviderRequired: Bool = false) throws {
        leave()
        identity = RoomIdentity(id: identity.id, name: name)
        let descriptor = RoomDescriptor(name: roomName, host: identity,
                                        translationProviderRequired: translationProviderRequired ? true : nil,
                                        startedAt: translationProviderRequired ? .now : nil)
        let secret = NearbyProtocol.makeCode()
        let listener = try NWListener(using: NearbyTLS.parameters(roomID: descriptor.id, code: secret))
        listener.newConnectionLimit = 12
        let service: NWListener.Service? = advertise
            ? .init(name: descriptor.name, type: NearbyProtocol.serviceType,
                    txtRecord: NWTXTRecord(["id": descriptor.id.uuidString,
                                           "hostID": identity.id.uuidString,
                                           "host": identity.name, "v": "1"]))
            : nil
        let currentID = descriptor.id
        discoveryStatus = advertise ? "Making this room visible nearby…" : nil
        listener.serviceRegistrationUpdateHandler = { @Sendable [weak self] change in
            Task { @MainActor [weak self] in
                guard let self, self.room?.id == currentID else { return }
                switch change {
                case .add: self.discoveryStatus = "Visible to nearby devices"
                case .remove: self.discoveryStatus = "Room is no longer visible nearby"
                @unknown default: break
                }
            }
        }
        listener.newConnectionHandler = { @Sendable [weak self] connection in
            Task { @MainActor [weak self] in
                guard let self, self.role == .hosting, self.room?.id == currentID else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.stateUpdateHandler = { @Sendable [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.room?.id == currentID else { return }
                if case .ready = state { self.listener?.service = service }
                if case .failed = state { self.leave(message: NearbyError.unavailable.localizedDescription) }
                if case .waiting = state { self.notice = NearbyError.unavailable.localizedDescription }
            }
        }
        self.listener = listener
        room = descriptor
        code = secret
        participants = [RoomParticipant(identity: identity)]
        role = .hosting
        notice = nil
        listener.start(queue: queue)
    }

    public func browse(name: String) {
        guard !role.isActive, role != .joining else { return }
        browser?.cancel()
        identity = RoomIdentity(id: identity.id, name: name)
        role = .browsing
        notice = nil
        discoveryStatus = "Looking for nearby rooms…"
        discovered = []
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NearbyProtocol.serviceType, domain: nil),
                                using: parameters)
        browser.browseResultsChangedHandler = { @Sendable [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self, self.role == .browsing else { return }
                self.discovered = results.compactMap { result in
                    guard case .bonjour(let txt) = result.metadata, txt["v"] == "1",
                          let id = txt["id"].flatMap(UUID.init(uuidString:)),
                          let hostID = txt["hostID"].flatMap(UUID.init(uuidString:)),
                          let name = txt["host"], name.count <= 32,
                          case .service(let title, _, _, _) = result.endpoint else { return nil }
                    return DiscoveredRoom(descriptor: .init(id: id, name: title,
                                                            host: .init(id: hostID, name: name)),
                                          endpoint: result.endpoint)
                }.sorted { $0.descriptor.name < $1.descriptor.name }
            }
        }
        browser.stateUpdateHandler = { @Sendable [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.role == .browsing else { return }
                if case .failed = state { self.notice = NearbyError.unavailable.localizedDescription }
                if case .waiting = state { self.notice = NearbyError.unavailable.localizedDescription }
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    public func stopBrowsing() {
        guard role == .browsing else { return }
        browser?.cancel()
        browser = nil
        discovered = []
        role = .idle
    }

    public func join(_ discovered: DiscoveredRoom, code: String, name: String? = nil) throws {
        guard !role.isActive else { return }
        if let name { identity = RoomIdentity(id: identity.id, name: name) }
        try join(descriptor: discovered.descriptor, endpoint: discovered.endpoint, code: code)
    }

    public func join(descriptor: RoomDescriptor, endpoint: NWEndpoint, code: String) throws {
        guard !role.isActive else { return }
        let parameters = try NearbyTLS.parameters(roomID: descriptor.id, code: code)
        leave()
        room = descriptor
        role = .joining
        notice = nil
        let connection = NearbyConnection(NWConnection(to: endpoint, using: parameters))
        let peer = prepareJoin(connection)
        connection.onReady = { [weak self, weak peer] in
            guard let self, let peer, self.hostPeer === peer else { return }
            self.send(.hello(version: NearbyProtocol.version, roomID: descriptor.id, identity: self.identity), to: peer)
        }
        connection.start()
    }

    public func join(invitation: RoomInvitation, name: String) {
        guard !role.isActive else { return }
        leave()
        role = .joining
        notice = nil
        let connection = WebGuestChannel(invitation: invitation, name: name)
        let peer = prepareJoin(connection)
        connection.onReady = { [weak self, weak peer] descriptor, identity in
            guard let self, let peer, self.hostPeer === peer else { return }
            self.identity = identity
            self.room = descriptor
            self.send(.hello(version: NearbyProtocol.version, roomID: descriptor.id, identity: identity), to: peer)
        }
        connection.start()
    }

    private func prepareJoin(_ connection: any RoomChannel) -> Peer {
        let peer = Peer(connection)
        hostPeer = peer
        connection.onPacket = { [weak self, weak peer] packet in
            guard let self, let peer, self.hostPeer === peer else { return }
            self.receiveFromHost(packet)
        }
        connection.onClose = { [weak self] in
            guard let self, self.hostPeer?.connection.id == connection.id else { return }
            self.leave(message: self.role == .joining ? NearbyError.timedOut.localizedDescription : NearbyError.disconnected.localizedDescription)
        }
        joinTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard self?.role == .joining else { return }
            self?.leave(message: NearbyError.timedOut.localizedDescription)
        }
        return peer
    }

    public func leave(message: String? = nil) {
        let wasActive = role.isActive || role == .joining
        if role == .hosting { broadcast(.end("The host ended this conversation.")) }
        role = .idle
        room = nil
        code = nil
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        joinTimeout?.cancel()
        joinTimeout = nil
        for peer in peers.values { peer.deadline?.cancel(); peer.connection.close(notify: false) }
        peers.removeAll()
        hostPeer?.connection.close(notify: false)
        hostPeer = nil
        finishAudio(throwing: NearbyError.disconnected)
        participants = []
        discoveryStatus = nil
        discovered = []
        resetHistory()
        translationProvider = nil
        for pending in forwardedAudio.values { pending.timeout.cancel() }
        forwardedAudio.removeAll()
        microphoneOwnerID = nil
        revokedMicrophones.removeAll()
        onTranslationProviderChanged?(false)
        notice = message
        if wasActive { onLeft?() }
    }

    public func requestMicrophone(_ enabled: Bool) {
        guard role.isActive else { return }
        if !enabled { finishAudio(throwing: CancellationError()) }
        if role == .hosting { microphoneRequested(identity, enabled: enabled) }
        else if let hostPeer { send(.microphoneRequest(enabled), to: hostPeer) }
    }

    /// Explicit fallback: mute the other devices and give this microphone the floor.
    /// Ordinary microphone requests keep each device's independent audio stream.
    public func takeMicrophone() {
        guard role.isActive else { return }
        if role == .hosting { microphoneRequested(identity, enabled: true, exclusive: true) }
        else if let hostPeer { send(.microphoneTake, to: hostPeer) }
    }

    public func setMicrophone(_ participantID: UUID, state: RoomMicrophoneState,
                              streamID: UUID? = nil, message: String? = nil) {
        if isTranslationProvider, let hostPeer {
            send(.translationMicrophoneState(participantID: participantID, state: state, streamID: streamID, message: message.map { String($0.prefix(120)) }), to: hostPeer)
            return
        }
        guard role == .hosting, let index = participants.firstIndex(where: { $0.id == participantID }) else { return }
        // A translation device may finish connecting an older microphone after
        // another person has taken the floor. Never revive that old stream.
        guard state == .off || (!revokedMicrophones.contains(participantID) &&
                               (microphoneOwnerID == nil || microphoneOwnerID == participantID)) else { return }
        if state == .off {
            for (id, pending) in forwardedAudio where pending.participantID == participantID {
                pending.timeout.cancel(); forwardedAudio.removeValue(forKey: id)
                peers[pending.peerID]?.receivingAudio = false
            }
        }
        participants[index].microphone = state
        participants[index].streamID = streamID
        if state == .off && microphoneOwnerID == participantID { microphoneOwnerID = nil }
        broadcast(.participants(participants))
        let peer = peers.values.first { $0.identity?.id == participantID }
        if state == .live, let streamID {
            if participantID == identity.id { onMicrophoneReady?(streamID) }
            else if let peer { send(.microphoneReady(streamID), to: peer) }
        } else if state == .off {
            if participantID == identity.id { onMicrophoneStopped?(message) }
            else if let peer { send(.microphoneStopped(message), to: peer) }
        }
    }

    public func sendAudio(_ samples: Data, streamID: UUID) async throws {
        guard role == .joined, let hostPeer,
              participants.contains(where: { $0.id == identity.id && $0.streamID == streamID && $0.microphone == .live }),
              pendingAudio == nil else { throw NearbyError.microphoneNotReady }
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard self?.pendingAudio?.id == id else { return }
                self?.finishAudio(throwing: AudioCaptureError.streamTooSlow)
            }
            pendingAudio = AudioAcknowledgment(id: id, continuation: continuation, timeout: timeout)
            do { try hostPeer.connection.send(.audio(id: id, streamID: streamID, samples: samples)) }
            catch { finishAudio(throwing: error) }
        }
    }

    public func publish(_ fragment: TranscriptFragment) {
        if isTranslationProvider, let hostPeer { send(.translationCaption(fragment), to: hostPeer); return }
        guard role == .hosting, let origin = fragment.origin,
              participants.contains(where: { $0.id == origin.participantID }) else { return }
        let key = historyKey(fragment)
        guard historyIDs.insert(key).inserted else { return }
        sequence += 1
        let event = RoomTranscriptEvent(sequence: sequence, fragment: fragment)
        history.append(event)
        historyBytes += fragment.text.utf8.count + 512
        while history.count > 1_500 || historyBytes > 1_000_000 {
            let removed = history.removeFirst()
            historyIDs.remove(historyKey(removed.fragment))
            historyBytes -= removed.fragment.text.utf8.count + 512
        }
        timeline.append(fragment)
        broadcast(.transcript(generation: generation, event: event))
    }

    public func clearTranscript() {
        guard role == .hosting else { return }
        resetHistory()
        broadcast(.reset(generation))
    }

    public func provideTranslation(_ enabled: Bool) {
        guard role == .joined, room?.translationProviderRequired == true, let hostPeer else { return }
        send(.translationOffer(enabled), to: hostPeer)
    }

    /// Starting a microphone in a TV room first needs a translation device.
    /// The caller must have loaded its own key before offering that role.
    public func startSharedMicrophone(canProvideTranslation: Bool, timeout: Duration = .seconds(8), exclusive: Bool = false) async throws {
        try Task.checkCancellation()
        guard role.isActive else { throw NearbyError.disconnected }
        if room?.translationProviderRequired == true && translationProvider == nil {
            guard canProvideTranslation else { throw NearbyError.translationRequired }
            provideTranslation(true)
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while translationProvider == nil {
                try Task.checkCancellation()
                guard role == .joined else { throw NearbyError.disconnected }
                guard ContinuousClock.now < deadline else { throw NearbyError.translationRequired }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try Task.checkCancellation()
        guard role.isActive else { throw NearbyError.disconnected }
        if exclusive { takeMicrophone() }
        else { requestMicrophone(true) }
    }

    private func microphoneRequested(_ identity: RoomIdentity, enabled: Bool, exclusive: Bool = false) {
        if enabled {
            guard participants.contains(where: { $0.id == identity.id }) else { return }
            revokedMicrophones.remove(identity.id)
            if exclusive {
                let previous = participants.filter { $0.id != identity.id && $0.microphone != .off }
                microphoneOwnerID = identity.id
                for person in previous {
                    revokedMicrophones.insert(person.id)
                    setMicrophone(person.id, state: .off, message: "\(identity.name) is speaking now. Tap Start microphone when it's your turn.")
                    if room?.translationProviderRequired == true {
                        if let provider = providerPeer { send(.translationMicrophone(person.identity, false), to: provider) }
                    } else { onMicrophoneRequest?(person.identity, false) }
                }
                if participants.first(where: { $0.id == identity.id })?.microphone != .off { return }
            } else { microphoneOwnerID = nil }
        } else if microphoneOwnerID == identity.id {
            microphoneOwnerID = nil
        }
        if room?.translationProviderRequired == true {
            guard let provider = providerPeer else {
                setMicrophone(identity.id, state: .off, message: enabled ? "Open Family Translator on a phone or Mac and tap Start translating. That device needs a saved OpenAI key." : nil)
                return
            }
            if !enabled { setMicrophone(identity.id, state: .off) }
            send(.translationMicrophone(identity, enabled), to: provider)
        } else { onMicrophoneRequest?(identity, enabled) }
    }

    private var providerPeer: Peer? {
        guard let translationProvider else { return nil }
        return peers.values.first { $0.identity?.id == translationProvider.id }
    }

    private func selectProvider(_ provider: RoomIdentity?) {
        microphoneOwnerID = nil
        revokedMicrophones.removeAll()
        translationProvider = provider
        for participant in participants where participant.microphone != .off {
            setMicrophone(participant.id, state: .off, message: "Translation provider changed. Tap Start microphone to resume.")
        }
        broadcast(.translationProvider(provider))
    }

    private func forwardAudio(id: UUID, streamID: UUID, samples: Data, from peer: Peer, identity: RoomIdentity) {
        guard let provider = providerPeer else {
            peer.receivingAudio = false
            setMicrophone(identity.id, state: .off, message: "The translation device disconnected.")
            return
        }
        guard forwardedAudio[id] == nil else { removePeer(peer.connection.id); return }
        let peerID = peer.connection.id
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.forwardedAudio[id] != nil else { return }
            self.setMicrophone(identity.id, state: .off, message: "The translation device stopped responding. Try again.")
            self.microphoneRequested(identity, enabled: false)
        }
        forwardedAudio[id] = .init(peerID: peerID, participantID: identity.id, timeout: timeout)
        send(.translationAudio(id: id, participantID: identity.id, streamID: streamID, samples: samples), to: provider)
    }

    private func accept(_ connection: NWConnection) {
        acceptChannel(NearbyConnection(connection))
    }

    func acceptChannel(_ channel: any RoomChannel) {
        guard peers.count < 12, participants.count < NearbyProtocol.maximumParticipants else {
            channel.close(notify: false); return
        }
        let peer = Peer(channel)
        peers[channel.id] = peer
        channel.onPacket = { [weak self, weak peer] packet in
            guard let peer else { return }
            self?.receive(packet, from: peer)
        }
        let id = channel.id
        channel.onClose = { [weak self] in self?.removePeer(id) }
        peer.deadline = Task { [weak self, weak peer] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard peer?.identity == nil else { return }
            self?.removePeer(id)
        }
        channel.start()
    }

    private func receive(_ packet: RoomPacket, from peer: Peer) {
        guard role == .hosting, let room else { return }
        if case .hello(let version, let roomID, let identity) = packet {
            guard peer.identity == nil, version == NearbyProtocol.version, roomID == room.id,
                  RoomIdentity(id: identity.id, name: identity.name) == identity,
                  !participants.contains(where: { $0.id == identity.id }),
                  participants.count < NearbyProtocol.maximumParticipants else {
                removePeer(peer.connection.id); return
            }
            peer.deadline?.cancel()
            peer.identity = identity
            participants.append(RoomParticipant(identity: identity))
            send(.welcome(.init(room: room, participants: participants, generation: generation,
                                sequence: sequence, history: history)), to: peer)
            if room.translationProviderRequired == true { send(.translationProvider(translationProvider), to: peer) }
            broadcast(.participants(participants))
            return
        }
        guard let identity = peer.identity else { removePeer(peer.connection.id); return }
        switch packet {
        case .microphoneRequest(let enabled): microphoneRequested(identity, enabled: enabled)
        case .microphoneTake: microphoneRequested(identity, enabled: true, exclusive: true)
        case .translationOffer(let enabled):
            guard room.translationProviderRequired == true else { removePeer(peer.connection.id); return }
            if enabled && translationProvider == nil { selectProvider(identity) }
            else if !enabled && translationProvider?.id == identity.id { selectProvider(nil) }
            else { send(.translationProvider(translationProvider), to: peer) }
        case .translationMicrophoneState(let participantID, let state, let streamID, let message):
            guard translationProvider?.id == identity.id else { removePeer(peer.connection.id); return }
            setMicrophone(participantID, state: state, streamID: streamID, message: message)
        case .translationCaption(let fragment):
            guard translationProvider?.id == identity.id,
                  let origin = fragment.origin else { removePeer(peer.connection.id); return }
            // The former transcriber may deliver a final delta after the floor
            // changes. Discard it without disconnecting the translation device.
            guard participants.contains(where: { $0.id == origin.participantID && $0.streamID == origin.streamID && $0.microphone == .live }) else { return }
            publish(fragment)
        case .translationAudioAcknowledged(let id):
            guard translationProvider?.id == identity.id else { removePeer(peer.connection.id); return }
            if let pending = forwardedAudio.removeValue(forKey: id) {
                pending.timeout.cancel()
                if let source = peers[pending.peerID] { source.receivingAudio = false; send(.audioAcknowledged(id), to: source) }
            }
        case .audio(let id, let streamID, let samples):
            guard !peer.receivingAudio else { removePeer(peer.connection.id); return }
            // A packet already in transit when another device takes the floor
            // must not eject this guest from the room.
            guard participants.contains(where: { $0.id == identity.id && $0.streamID == streamID && $0.microphone == .live }) else {
                send(.audioAcknowledged(id), to: peer)
                return
            }
            peer.receivingAudio = true
            if room.translationProviderRequired == true {
                forwardAudio(id: id, streamID: streamID, samples: samples, from: peer, identity: identity)
                return
            }
            guard let onAudio else { removePeer(peer.connection.id); return }
            Task { [weak self, weak peer] in
                do {
                    try await onAudio(identity.id, streamID, samples)
                    guard let self, let peer, self.peers[peer.connection.id] === peer else { return }
                    peer.receivingAudio = false
                    self.send(.audioAcknowledged(id), to: peer)
                } catch {
                    guard let self, let peer, self.peers[peer.connection.id] === peer else { return }
                    peer.receivingAudio = false
                    self.onMicrophoneRequest?(identity, false)
                    self.setMicrophone(identity.id, state: .off, message: error.localizedDescription)
                }
            }
        default: removePeer(peer.connection.id)
        }
    }

    private func receiveFromHost(_ packet: RoomPacket) {
        guard role == .joining || role == .joined else { return }
        switch packet {
        case .welcome(let snapshot):
            guard role == .joining, snapshot.room.id == room?.id, snapshot.room.host.id == room?.host.id,
                  snapshot.participants.contains(where: { $0.id == identity.id }) else {
                leave(message: NearbyError.invalidPacket.localizedDescription); return
            }
            joinTimeout?.cancel()
            room = snapshot.room
            participants = snapshot.participants
            generation = snapshot.generation
            sequence = snapshot.sequence
            history = snapshot.history
            timeline.clear()
            for event in snapshot.history { timeline.append(event.fragment) }
            role = .joined
            onJoined?()
        case .participants(let participants):
            guard role == .joined, participants.contains(where: { $0.id == identity.id }) else { return }
            for removed in self.participants where !participants.contains(where: { $0.id == removed.id }) { onMemberLeft?(removed.id) }
            self.participants = participants
        case .translationProvider(let provider):
            guard role == .joined, room?.translationProviderRequired == true else { return }
            let wasProvider = isTranslationProvider
            translationProvider = provider
            if isTranslationProvider != wasProvider { onTranslationProviderChanged?(isTranslationProvider) }
        case .translationMicrophone(let participant, let enabled):
            guard isTranslationProvider else { return }
            onMicrophoneRequest?(participant, enabled)
        case .translationAudio(let id, let participantID, let streamID, let samples):
            guard isTranslationProvider, let onAudio else { return }
            Task { [weak self] in
                do {
                    try await onAudio(participantID, streamID, samples)
                    guard let self, self.isTranslationProvider, let hostPeer = self.hostPeer else { return }
                    self.send(.translationAudioAcknowledged(id), to: hostPeer)
                } catch {
                    self?.setMicrophone(participantID, state: .off, message: error.localizedDescription)
                }
            }
        case .microphoneReady(let streamID):
            guard role == .joined else { return }
            onMicrophoneReady?(streamID)
        case .microphoneStopped(let message):
            finishAudio(throwing: CancellationError())
            onMicrophoneStopped?(message)
        case .audioAcknowledged(let id):
            guard pendingAudio?.id == id else { return }
            finishAudio()
        case .transcript(let generation, let event):
            guard role == .joined, generation == self.generation, event.sequence > sequence else { return }
            // TCP and the single receive chain preserve the host's event order.
            sequence = event.sequence
            timeline.append(event.fragment)
        case .reset(let generation):
            self.generation = generation
            sequence = 0
            timeline.clear()
        case .end(let message): leave(message: String(message.prefix(200)))
        default: leave(message: NearbyError.invalidPacket.localizedDescription)
        }
    }

    private func removePeer(_ id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.deadline?.cancel()
        peer.connection.close(notify: false)
        if let member = peer.identity {
            for (id, pending) in forwardedAudio where pending.participantID == member.id {
                pending.timeout.cancel(); forwardedAudio.removeValue(forKey: id)
            }
            participants.removeAll { $0.id == member.id }
            if microphoneOwnerID == member.id { microphoneOwnerID = nil }
            revokedMicrophones.remove(member.id)
            if translationProvider?.id == member.id { selectProvider(nil) }
            onMemberLeft?(member.id)
            broadcast(.participants(participants))
        }
    }

    private func send(_ packet: RoomPacket, to peer: Peer) {
        do { try peer.connection.send(packet) }
        catch { if role == .hosting { removePeer(peer.connection.id) } else { leave(message: NearbyError.disconnected.localizedDescription) } }
    }

    private func broadcast(_ packet: RoomPacket) {
        for peer in Array(peers.values) where peer.identity != nil { send(packet, to: peer) }
    }

    private func finishAudio(throwing error: Error? = nil) {
        guard let pending = pendingAudio else { return }
        pendingAudio = nil
        pending.timeout.cancel()
        if let error { pending.continuation.resume(throwing: error) }
        else { pending.continuation.resume() }
    }

    private func resetHistory() {
        generation = UUID()
        sequence = 0
        history.removeAll()
        historyIDs.removeAll()
        historyBytes = 0
        timeline.clear()
    }

    private func historyKey(_ fragment: TranscriptFragment) -> String {
        "\(fragment.origin?.streamID.uuidString ?? ""):\(fragment.source.rawValue):\(fragment.id)"
    }
}
