import AVFoundation
import Foundation
import Testing
@testable import StillnoteCore

/// Three seconds at 16 kHz. Only the middle second has a tone.
func writeCLIRecording(_ url: URL, compressed: Bool = false) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
    buffer.frameLength = 48_000
    for index in 0..<48_000 {
        let tone = Float(sin(2 * Double.pi * 440 * Double(index) / 16_000))
        buffer.floatChannelData![0][index] = (16_000..<32_000).contains(index) ? tone * 0.5 : 0
    }
    let settings: [String: Any] = compressed
        ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: 16_000]
        : format.settings
    let file = try AVAudioFile(forWriting: url, settings: settings)
    try file.write(from: buffer)
    file.close()
}

@Suite struct RecordingImportTests {
    @Test func relativePathIsResolvedByCaller() throws {
        let command = try CommandCatalog.parse(["import", "samples/my meeting.wav", "--wait", "--speakers", "2"])
        #expect(command.request.positionals == [FileManager.default.currentDirectoryPath + "/samples/my meeting.wav"])
        #expect(command.waitForTranscription && !command.request.has("wait") && command.spec.requiresApp)
    }

    @Test func validatesBeforeInsertionAndRollsBackCopiedMedia() async throws {
        let paths = try temporaryPaths()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: paths.dataDirectory.deletingLastPathComponent()) }
        let store = try Store(paths: paths)
        let source = paths.dataDirectory.appendingPathComponent("Input file.wav")
        func save(_ url: URL, into target: Store) async throws -> Meeting {
            try await RecordingImport.save(from: url, title: "", language: "en", speakerCount: 2, store: target)
        }
        await #expect(throws: ValidationError.self) { try await save(source, into: store) }
        await #expect(throws: ValidationError.self) { try await save(paths.dataDirectory, into: store) }
        try Data().write(to: source)
        await #expect(throws: ValidationError.self) { try await save(source, into: store) }
        try Data("invalid".utf8).write(to: source)
        await #expect(throws: SpeechError.self) { try await save(source, into: store) }
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(Validation.maxAudioBytes) + 1)
        try handle.close()
        await #expect(throws: ValidationError.self) { try await save(source, into: store) }
        try manager.removeItem(at: source)
        try writeCLIRecording(source)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
        if !manager.isReadableFile(atPath: source.path) {
            await #expect(throws: ValidationError.self) { try await save(source, into: store) }
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        let original = try Data(contentsOf: source)
        let audio = paths.audioURL("any").deletingLastPathComponent()
        let before = try manager.contentsOfDirectory(atPath: audio.path)
        let readOnly = try Store(paths: paths, readOnly: true)
        await #expect(throws: StoreError.self) { try await save(source, into: readOnly) }
        #expect(try manager.contentsOfDirectory(atPath: audio.path) == before)
        #expect(try await store.list().isEmpty)
        let alias = paths.dataDirectory.appendingPathComponent("Alias.wav")
        try manager.createSymbolicLink(at: alias, withDestinationURL: source)
        let saved = try await save(alias, into: store)
        #expect(saved.automaticTitle && saved.title == "Alias" && saved.source == .import && !saved.hasVideo)
        #expect(saved.speakerCount == 2 && saved.language == "en" && saved.duration == 3)
        let destination = paths.audioURL(saved.id)
        #expect(try Data(contentsOf: source) == original)
        try manager.removeItem(at: source)
        #expect(try Data(contentsOf: destination) == original)
        #expect(try manager.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int == 0o600)
    }
}
