import AVFoundation
import Darwin
import Foundation

public struct MediaPath: Codable, Hashable, Sendable {
    public let kind: String
    public let path: String
    public let exists: Bool

    init(kind: String, url: URL) {
        self.kind = kind
        path = url.path
        exists = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}

struct AudioClip: Codable, Hashable, Sendable {
    let id: String
    let format: String
    let path: String
    let duration: Double
}

extension CommandRunner {
    static func mediaPaths(_ meeting: Meeting, paths: Paths) -> [MediaPath] {
        var files = [MediaPath(kind: "audio", url: paths.audioURL(meeting.id))]
        if meeting.hasVideo { files.append(MediaPath(kind: "video", url: paths.videoURL(meeting.id))) }
        return files
    }

    /// Decode the extensionless recording via a short-lived alias in a private staging
    /// directory beside the destination. Never create convenience links inside the library.
    static func exportAudio(_ request: CLIRequest, meeting: Meeting, paths: Paths) throws -> CLIResponse {
        guard request.value("format") == nil || request.value("format") == "wav",
              request.value("from") != nil, request.value("to") != nil,
              let out = request.value("out"), out.hasPrefix("/"), !out.utf8.contains(0) else {
            throw CLIError.usage("Audio export needs --from, --to and --out <file.wav> without a document format.")
        }
        let window = try MediaWindow(request)
        let manager = FileManager.default
        let destination = URL(fileURLWithPath: out).standardizedFileURL
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        guard destination.pathExtension.lowercased() == "wav", !manager.fileExists(atPath: destination.path),
              (try? parent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CLIError.usage("Choose a new .wav file in an existing folder.")
        }
        var relationship = FileManager.URLRelationship.other
        try manager.getRelationship(&relationship, ofDirectoryAt: paths.dataDirectory, toItemAt: parent)
        guard relationship == .other else {
            throw CLIError.usage("Save the excerpt outside the Stillnote library.")
        }
        let stored = paths.audioURL(meeting.id)
        guard (try? stored.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw CLIError.failed("This meeting's saved audio is missing.")
        }
        let scratch = parent.appendingPathComponent(".stillnote-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let suffix = URL(fileURLWithPath: meeting.audioName).pathExtension
        let source = scratch.appendingPathComponent("input").appendingPathExtension(suffix.isEmpty ? "wav" : suffix)
        try manager.createSymbolicLink(at: source, withDestinationURL: stored)
        let input = try AVAudioFile(forReading: source)
        let rate = input.processingFormat.sampleRate
        guard rate.isFinite, rate > 0, input.length > 0, window.to <= Double(input.length) / rate,
              meeting.duration <= 0 || window.to <= meeting.duration,
              let start = Int64(exactly: (window.from * rate).rounded()),
              let end = Int64(exactly: (window.to * rate).rounded()), end > start, end <= input.length else {
            throw CLIError.usage("Choose at least one audio frame within the saved recording.")
        }
        // Cleanup is baked into the stored file. Adding cleanup.head would trim twice.
        let temporary = scratch.appendingPathComponent("clip.wav")
        try RecordingSplit.writeFrames(input, range: start..<end, to: temporary)
        let verification = try AVAudioFile(forReading: temporary)
        guard verification.length == end - start else { throw CLIError.failed("The audio excerpt was incomplete.") }
        try Task.checkCancellation()
        // Exclusive rename rejects existing files, including dangling symlinks, even if the
        // destination was created by another process while the excerpt was being written.
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CLIError.failed("Could not save the excerpt. Choose an unused, writable destination.")
        }
        let payload = AudioClip(id: meeting.id, format: "wav", path: destination.path, duration: Double(end - start) / rate)
        return try .success("Exported \(payload.duration) seconds of saved audio to \(destination.path)", payload)
    }
}
