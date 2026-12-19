import AVFoundation
import Foundation
import LiveKit
import Observation

@MainActor
@Observable
final class HostedVoice: NSObject, RoomDelegate {
    private(set) var joined = false
    private(set) var microphone = false
    private(set) var changingMicrophone = false
    var volume = 1.0 { didSet { applyVolume() } }
    var onLeft: (() -> Void)?
    @ObservationIgnored private var room: Room?
    @ObservationIgnored private var connecting: Task<Void, Error>?
    @ObservationIgnored private var disconnecting: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    var isUsingAudio: Bool { room != nil || disconnecting != nil }

    func join(url: String, token: String, key: String) async throws {
        let ticket = generation
        await disconnecting?.value
        guard ticket == generation, !Task.isCancelled else { return }
        guard room == nil else { return }
        let active = Room(delegate: self, roomOptions: RoomOptions(encryptionOptions: .sharedKey(key)))
        room = active
        let operation = Task { try await active.connect(url: url, token: token) }
        connecting = operation
        do {
            try await operation.value
            guard room === active else { return }
            connecting = nil
            joined = true
            applyVolume()
        } catch {
            guard room === active else { return }
            connecting = nil
            leave()
            throw Failure.unavailable
        }
    }

    func setMicrophone(_ enabled: Bool) async throws {
        guard let active = room, joined, !changingMicrophone, microphone != enabled else { return }
        changingMicrophone = true
        defer { if room === active { changingMicrophone = false } }
        if enabled {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard room === active, !Task.isCancelled else { return }
            guard granted else { throw Failure.microphone }
        }
        do {
            _ = try await active.localParticipant.setMicrophone(enabled: enabled)
            guard room === active else { return }
            microphone = active.localParticipant.isMicrophoneEnabled()
            guard microphone == enabled else { throw enabled ? Failure.microphone : Failure.mute }
        } catch {
            guard room === active else { return }
            if !enabled { leave() }
            throw enabled ? Failure.microphone : Failure.mute
        }
    }

    func suspendMicrophone() {
        if changingMicrophone {
            leave()
        } else if microphone {
            let ticket = generation
            Task { [weak self] in
                guard let self, ticket == self.generation else { return }
                try? await self.setMicrophone(false)
            }
        }
    }

    func leave() {
        generation += 1
        let active = room
        let operation = connecting
        operation?.cancel()
        connecting = nil
        room = nil
        joined = false
        microphone = false
        changingMicrophone = false
        if let active {
            disconnecting = Task { [weak self] in
                if let operation { _ = await operation.result }
                await active.disconnect()
                guard let self, self.room == nil else { return }
                self.disconnecting = nil
                self.onLeft?()
            }
        }
    }

    private func applyVolume() {
        guard let room else { return }
        for participant in room.remoteParticipants.values {
            for publication in participant.audioTracks {
                (publication.track as? RemoteAudioTrack)?.volume = volume
            }
        }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in
            if self.room === room { (publication.track as? RemoteAudioTrack)?.volume = volume }
        }
    }

    nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor in if self.room === room, joined { leave() } }
    }

    enum Failure: LocalizedError {
        case unavailable, microphone, mute
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Voice is unavailable. Playback sync is still connected."
            case .microphone: return "Couldn’t open the microphone. Check microphone access in Settings."
            case .mute: return "Voice disconnected because the microphone couldn’t be muted."
            }
        }
    }
}
