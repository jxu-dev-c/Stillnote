import Foundation

/// The picker and the command share exactly one import. The saved file belongs to the
/// library, even for a symlink or a movie with an audio track. No screen recording is created.
public enum RecordingImport {
    public static func save(from url: URL, title: String, language: String, speakerCount: Int?,
                            store: Store) async throws -> Meeting {
        let language = try Validation.language(language)
        let count = try Validation.speakerCount(speakerCount)
        let manager = FileManager.default
        let source = url.resolvingSymlinksInPath()
        guard url.isFileURL, manager.isReadableFile(atPath: source.path),
              let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true else {
            throw ValidationError("Choose an existing, readable local audio or movie file.")
        }
        guard let size = info.fileSize, size > 0 else { throw ValidationError("The audio file is empty.") }
        guard size <= Validation.maxAudioBytes else { throw ValidationError("Audio files must be at most 2 GB.") }
        let duration = try await AudioDecoder.probeDuration(source)
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let meeting = try Meeting.imported(id: id, from: url, title: title, language: language,
                                           speakerCount: count, duration: duration)
        let destination = store.paths.audioURL(id)
        try Task.checkCancellation()
        try manager.copyItem(at: source, to: destination)
        do {
            let copy = try destination.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard copy.isRegularFile == true, copy.fileSize == size else {
                throw ValidationError("The recording changed during import.")
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            try Task.checkCancellation()
            return try await store.insert(meeting)
        } catch {
            try? manager.removeItem(at: destination)
            throw error
        }
    }
}
