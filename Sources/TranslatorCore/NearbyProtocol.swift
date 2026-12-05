import CryptoKit
import Foundation

public struct RoomIdentity: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        let cleaned = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = String((trimmed.isEmpty ? "Guest" : trimmed).prefix(32))
    }
}

public enum RoomMicrophoneState: String, Codable, Sendable { case off, connecting, live }

public struct RoomParticipant: Codable, Equatable, Identifiable, Sendable {
    public let identity: RoomIdentity
    public var microphone: RoomMicrophoneState = .off
    public var streamID: UUID?
    public var id: UUID { identity.id }

    public init(identity: RoomIdentity) { self.identity = identity }
}

public struct RoomDescriptor: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let host: RoomIdentity
    public let translationProviderRequired: Bool?
    public let startedAt: Date?

    public init(id: UUID = UUID(), name: String, host: RoomIdentity, translationProviderRequired: Bool? = nil, startedAt: Date? = nil) {
        self.id = id
        self.name = RoomIdentity(name: name).name
        self.host = host
        self.translationProviderRequired = translationProviderRequired
        self.startedAt = startedAt
    }
}

public struct RoomTranscriptEvent: Codable, Equatable, Sendable {
    public let sequence: Int
    public let fragment: TranscriptFragment
}

public struct RoomSnapshot: Codable, Sendable {
    public let room: RoomDescriptor
    public let participants: [RoomParticipant]
    public let generation: UUID
    public let sequence: Int
    public let history: [RoomTranscriptEvent]
}

enum RoomPacket: Codable, Sendable {
    case hello(version: Int, roomID: UUID, identity: RoomIdentity)
    case welcome(RoomSnapshot)
    case participants([RoomParticipant])
    case microphoneRequest(Bool)
    case microphoneTake
    case microphoneReady(UUID)
    case microphoneStopped(String?)
    case audio(id: UUID, streamID: UUID, samples: Data)
    case audioAcknowledged(UUID)
    case transcript(generation: UUID, event: RoomTranscriptEvent)
    case reset(UUID)
    case end(String)
    case translationOffer(Bool)
    case translationProvider(RoomIdentity?)
    case translationMicrophone(RoomIdentity, Bool)
    case translationMicrophoneState(participantID: UUID, state: RoomMicrophoneState, streamID: UUID?, message: String?)
    case translationAudio(id: UUID, participantID: UUID, streamID: UUID, samples: Data)
    case translationAudioAcknowledged(UUID)
    case translationCaption(TranscriptFragment)
}

public enum NearbyError: LocalizedError, Sendable, Equatable {
    case invalidCode, unavailable, disconnected, invalidPacket, roomFull, timedOut, microphoneNotReady, translationRequired

    public var errorDescription: String? {
        switch self {
        case .invalidCode: "Enter the 12-character room code shown on the host device."
        case .unavailable: "Nearby sharing is unavailable. Allow Local Network access in Settings and connect the devices to the same Wi-Fi."
        case .disconnected: "The connection to the host ended. Rejoin the room to continue."
        case .invalidPacket: "The other device sent an incompatible message. Check that both apps are up to date."
        case .roomFull: "This room already has eight devices."
        case .timedOut: "Could not join the room. Check the room code, Wi-Fi, and that the host app is open."
        case .microphoneNotReady: "The shared microphone is not ready. Tap Start listening to try again."
        case .translationRequired: "This TV room needs a phone or Mac with an OpenAI key to start translation."
        }
    }
}

public enum NearbyProtocol {
    public static let version = 1
    public static let serviceType = "_family-hu._tcp"
    public static let maximumParticipants = 8
    static let maximumPacketBytes = 2 * 1_024 * 1_024
    static let maximumAudioBytes = 32_768
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

    public static func makeCode() -> String {
        String((0..<12).map { _ in alphabet.randomElement()! })
    }

    public static func normalizeCode(_ value: String) throws -> String {
        let result = value.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard result.count == 12, result.allSatisfy({ alphabet.contains($0) }) else { throw NearbyError.invalidCode }
        return result
    }

    public static func displayCode(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 4).map { offset in
            String(code.dropFirst(offset).prefix(4))
        }.joined(separator: "-")
    }

    static func key(roomID: UUID, code: String) throws -> Data {
        let normalized = try normalizeCode(code)
        return Data(SHA256.hash(data: Data("family-hu-v1:\(roomID.uuidString):\(normalized)".utf8)))
    }

    static func encode(_ packet: RoomPacket) throws -> Data {
        let data = try JSONEncoder().encode(packet)
        guard !data.isEmpty, data.count <= maximumPacketBytes else { throw NearbyError.invalidPacket }
        return data
    }

    static func decode(_ data: Data) throws -> RoomPacket {
        guard !data.isEmpty, data.count <= maximumPacketBytes else { throw NearbyError.invalidPacket }
        let packet = try JSONDecoder().decode(RoomPacket.self, from: data)
        switch packet {
        case .audio(_, _, let samples), .translationAudio(_, _, _, let samples):
            guard !samples.isEmpty, samples.count <= maximumAudioBytes, samples.count.isMultiple(of: 2) else {
                throw NearbyError.invalidPacket
            }
        case .welcome(let snapshot):
            guard snapshot.participants.count <= maximumParticipants, snapshot.history.count <= 1_500,
                  snapshot.sequence >= 0, snapshot.history.allSatisfy({ valid($0.fragment) }) else {
                throw NearbyError.invalidPacket
            }
        case .participants(let people):
            guard people.count <= maximumParticipants else { throw NearbyError.invalidPacket }
        case .transcript(_, let event):
            guard event.sequence > 0, valid(event.fragment) else { throw NearbyError.invalidPacket }
        case .translationCaption(let fragment):
            guard valid(fragment) else { throw NearbyError.invalidPacket }
        case .translationMicrophoneState(_, let state, let streamID, let message):
            guard (state == .live) == (streamID != nil), (message?.utf8.count ?? 0) <= 500 else { throw NearbyError.invalidPacket }
        default: break
        }
        return packet
    }

    private static func valid(_ fragment: TranscriptFragment) -> Bool {
        fragment.id.utf8.count <= 256 && fragment.text.utf8.count <= 8_192 &&
        fragment.startMilliseconds >= 0 && fragment.endMilliseconds >= fragment.startMilliseconds &&
        (fragment.origin?.name.count ?? 0) <= 32
    }
}
