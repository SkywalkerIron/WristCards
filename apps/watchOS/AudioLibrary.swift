import Foundation
import AVFoundation
import CryptoKit
import WristCore

actor AudioLibrary {
    private let folder: URL
    private var tasks: [String: Task<URL, Error>] = [:]

    init(root: URL) throws {
        folder = root.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func location(_ id: String) throws -> URL {
        guard id.count == 64, id.allSatisfy({ $0.isHexDigit }) else { throw BridgeError.damagedAudio }
        return folder.appendingPathComponent(id).appendingPathExtension("mp3")
    }

    private func verified(_ data: Data, media: Media) -> Bool {
        Int64(data.count) == media.size &&
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == media.id
    }

    func usage() throws -> Int64 {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "mp3" }
            .reduce(0) { try $0 + Int64($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    func clear() throws {
        for task in tasks.values { task.cancel() }
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where file.pathExtension == "mp3" { try FileManager.default.removeItem(at: file) }
    }

    func fetch(_ media: Media, preferences: StudyPreferences, client: BridgeClient) async throws -> URL {
        let url = try location(media.id)
        if let data = try? Data(contentsOf: url, options: .mappedIfSafe), verified(data, media: media) {
            return url
        }
        guard preferences.audio != .none else { throw BridgeError.server(403, "audio_disabled") }
        if let task = tasks[media.id] { return try await task.value }
        guard media.size > 0, media.size <= 32 * 1024 * 1024 else { throw BridgeError.damagedAudio }
        let job = Task<URL, Error> {
            let bytes = try await client.audio(id: media.id, wifiOnly: preferences.wifiOnly)
            try Task.checkCancellation()
            guard verified(bytes, media: media) else { throw BridgeError.damagedAudio }
            let budget = Int64(max(1, min(2048, preferences.cacheMB))) * 1_048_576
            let replaced = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard try usage() - Int64(replaced) + media.size <= budget else { throw BridgeError.storageFull }
            try bytes.write(to: url, options: .atomic)
            return url
        }
        tasks[media.id] = job
        defer { tasks[media.id] = nil }
        return try await job.value
    }
}

@MainActor
final class Pronunciation {
    private var player: AVAudioPlayer?
    func stop() {
        player?.stop()
        player = nil
    }
    func play(_ file: URL, volume: Double) async throws {
        guard volume > 0 else { return }
        let session = AVAudioSession.sharedInstance()
        // Short, optional foreground sounds. Never force a media playback route.
        try session.setCategory(.ambient, mode: .default, options: [])
        try Task.checkCancellation()
        let sound = try AVAudioPlayer(contentsOf: file)
        sound.volume = Float(min(1, volume))
        player = sound
        guard sound.play() else { throw BridgeError.damagedAudio }
        while sound.isPlaying {
            try await Task.sleep(for: .milliseconds(60))
        }
        if player === sound { player = nil }
    }
}
