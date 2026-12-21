import AVFoundation
import Foundation
import Testing
@testable import StillnoteCore

@Suite struct MediaCommandTests {
    private func read(_ args: [String], _ store: Store) async throws -> CLIResponse {
        let request = try CommandCatalog.parse(args).request
        return try #require(try await CommandRunner.read(request, store: store))
    }

    @Test(arguments: [false, true])
    func pathsAndClipsUseSavedPlaybackTimeWithoutLibraryLinks(compressed: Bool) async throws {
        let paths = try temporaryPaths()
        let manager = FileManager.default
        let root = paths.dataDirectory.deletingLastPathComponent()
        defer { try? manager.removeItem(at: root) }
        let store = try Store(paths: paths)
        let source = root.appendingPathComponent(compressed ? "Test.m4a" : "Test.wav")
        try writeCLIRecording(source, compressed: compressed)
        let meeting = try await RecordingImport.save(from: source, title: "Trimmed", language: "en", speakerCount: nil, store: store)
        let id = meeting.id
        try await store.update(id) { $0.cleanup = MeetingCleanup(originalDuration: 13, head: 9, tail: 1) }
        let offline = try Store(paths: paths, readOnly: true)
        for reader in [store, offline] {
            let plain = try await read(["show", id], reader)
            #expect(try plain.payload?.decoded(MeetingPayload.self).paths == nil)
            #expect(!plain.message.contains(paths.audioURL(id).path))
            let shown = try await read(["show", id, "--paths"], reader)
            let files = try #require(try shown.payload?.decoded(MeetingPayload.self).paths)
            #expect(files.count == 1 && files[0].kind == "audio" && files[0].exists)
            #expect(files[0].path == paths.audioURL(id).path && shown.message.contains(files[0].path))
            let destination = root.appendingPathComponent("Output \(reader.readOnly).wav")
            let clip = try await read(["export", id, "--audio", "--from", "00:01.25", "--to", "1.75",
                                       "--out", destination.path], reader)
            let detail = try #require(try clip.payload?.decoded(AudioClip.self))
            #expect(detail.format == "wav" && detail.duration == 0.5)
            #expect(try manager.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int == 0o600)
            let output = try AVAudioFile(forReading: destination)
            #expect(output.length == 8000)
            let sample = try #require(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 8000))
            try output.read(into: sample)
            let values = UnsafeBufferPointer(start: sample.floatChannelData![0], count: Int(sample.frameLength))
            #expect((values.max() ?? 0) > 0.4)
        }
        #expect(!manager.fileExists(atPath: paths.dataDirectory.appendingPathComponent("media").path))
        #expect(try Data(contentsOf: paths.audioURL(id)) == Data(contentsOf: source))
        if !compressed {
            // A split part has its own time origin even when its parent's trim was nonzero.
            var parent = meeting
            parent.duration = RecordingSplit.partSeconds + 3
            let part = try #require(try RecordingSplit.parts(parent).last)
            try await store.insert(part)
            try manager.copyItem(at: source, to: paths.audioURL(part.id))
            let url = root.appendingPathComponent("part.wav")
            let result = try await read(["export", part.id, "--audio", "--from", "1", "--to", "2", "--out", url.path], offline)
            #expect(try result.payload?.decoded(AudioClip.self).duration == 1)
        }
    }

    @Test func missingVideoAndUnsafeOrInvalidExportsLeaveNoPartialFiles() async throws {
        let paths = try temporaryPaths()
        let manager = FileManager.default
        let root = paths.dataDirectory.deletingLastPathComponent()
        defer { try? manager.removeItem(at: root) }
        let store = try Store(paths: paths)
        let meeting = Meeting(id: "m", title: "Call", audioName: "a.wav", language: "en",
                              speakerCount: nil, duration: 3, videoName: "call.mp4")
        try await store.insert(meeting)
        let shown = try await read(["show", "m", "--paths"], store)
        let files = try #require(try shown.payload?.decoded(MeetingPayload.self).paths)
        #expect(files.map(\.kind) == ["audio", "video"] && files.allSatisfy { !$0.exists })
        let destination = root.appendingPathComponent("clip.wav")
        let args = ["export", "m", "--audio", "--from", "0", "--to", "1", "--out"]
        await #expect(throws: CLIError.self) { try await read(args + [destination.path], store) }
        let source = root.appendingPathComponent("source.wav")
        try writeCLIRecording(source)
        try manager.copyItem(at: source, to: paths.audioURL("m"))
        let original = try Data(contentsOf: source)
        for bad in [source, paths.audioURL("m"), root, root.appendingPathComponent("x.mp3"),
                    paths.audioDirectory.appendingPathComponent("new.wav")] {
            await #expect(throws: CLIError.self) { try await read(args + [bad.path], store) }
        }
        for extra in [["--format", "md"], ["--from", "1"], ["--audio"], ["--audio", "--from", "2", "--to", "1"],
                      ["--audio", "--from", "0", "--to", "4"], ["--audio", "--from", "0", "--to", "0.000001"]] {
            if extra == ["--format", "md"] {
                await #expect(throws: CLIError.self) { try await read(args + [destination.path] + extra, store) }
            } else {
                await #expect(throws: CLIError.self) { try await read(["export", "m", "--out", destination.path] + extra, store) }
            }
        }
        try manager.createSymbolicLink(at: destination, withDestinationURL: root.appendingPathComponent("missing.wav"))
        await #expect(throws: CLIError.self) { try await read(args + [destination.path], store) }
        #expect(try manager.destinationOfSymbolicLink(atPath: destination.path).hasSuffix("missing.wav"))
        #expect(try manager.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".stillnote-") })
        #expect(try Data(contentsOf: source) == original)
    }
}
