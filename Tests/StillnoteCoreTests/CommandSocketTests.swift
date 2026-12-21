import Foundation
import Testing
import os

@testable import StillnoteCore

/// Short directory names on purpose: `sockaddr_un.sun_path` is only 104 bytes, and the system
/// temporary directory already spends some of them.
private func socketPath() -> String {
    let directory = "/tmp/sn-\(UUID().uuidString.prefix(8))"
    try? FileManager.default.createDirectory(
        atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    return directory + "/cli.sock"
}

/// Answers one request per connection on a background thread, the way the app's server does.
private func serve(
    _ listener: CommandListener, count: Int = 1, handler: @escaping @Sendable (CLIRequest) -> CLIResponse
) {
    Thread.detachNewThread {
        for _ in 0..<count {
            guard let connection = listener.accept() else { return }
            defer { connection.close() }
            guard let line = try? connection.readLine(),
                  let request = try? JSONDecoder().decode(CLIRequest.self, from: Data(line.utf8)),
                  let encoded = try? JSONEncoder().encode(handler(request))
            else { continue }
            try? connection.write(line: String(decoding: encoded, as: UTF8.self))
        }
    }
}

@Suite struct CommandSocketTests {
    private func stalledClient(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        try CommandSocket.withAddress(path) { address, length in
            try #require(Darwin.connect(fd, address, length) == 0)
        }
        return fd
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func stalledPeersAndSlowHandlersDoNotBlockReadsAndShutdownDrainsClients() async throws {
        let path = socketPath()
        let entered = OSAllocatedUnfairLock(initialState: false)
        let service = try CommandService(path: path, maximumConnections: 3) { request in
            if request.command == ["name"] {
                entered.withLock { $0 = true }
                try? await Task.sleep(for: .seconds(60))
            }
            return CLIResponse(message: request.command.joined(separator: " "))
        }
        defer { service.stop() }
        let stalled = try stalledClient(path)
        defer { Darwin.close(stalled) }
        let slow = Task.detached {
            try? CommandClient.send(CLIRequest(command: ["name"]), to: path, timeout: 5)
        }
        try await waitUntil { service.activeConnections == 2 }
        try await waitUntil { entered.withLock { $0 } }
        for command in [["status"], ["list"], ["record", "status"]] {
            let reply = try await Task.detached {
                try CommandClient.send(CLIRequest(command: command), to: path, timeout: 2)
            }.value
            #expect(reply.message == command.joined(separator: " "))
        }
        let third = try stalledClient(path)
        let waiting = try stalledClient(path)
        defer { Darwin.close(waiting) }
        try await waitUntil { service.activeConnections == 3 }
        Darwin.close(third)
        let request = try JSONEncoder().encode(CLIRequest(command: ["status"])) + Data([10])
        CommandSocket.disableSigPipe(waiting)
        try #require(request.withUnsafeBytes { Darwin.write(waiting, $0.baseAddress!, $0.count) } == request.count)
        CommandSocket.setTimeout(waiting, 2)
        var byte: UInt8 = 0
        #expect(Darwin.read(waiting, &byte, 1) == 1)
        try await waitUntil { service.activeConnections == 2 }
        service.stop()
        try await waitUntil { service.activeConnections == 0 }
        #expect(await slow.value == nil)
        #expect(!CommandSocket.isListening(at: path))
        let replacement = try CommandListener(path: path)
        replacement.close()
    }

    @Test func stoppingDuringAcceptOrAtCapacityReleasesTheSocket() async throws {
        let path = socketPath()
        for index in 0..<20 {
            let service = try CommandService(path: path, maximumConnections: 1) { _ in
                CLIResponse(message: "ok")
            }
            let fd = try stalledClient(path)
            if index.isMultiple(of: 2) { try await waitUntil { service.activeConnections == 1 } }
            service.stop()
            Darwin.close(fd)
            try await waitUntil { service.activeConnections == 0 }
        }
        let listener = try CommandListener(path: path)
        listener.close()
    }

    @Test func oversizedRepliesFailEvenWhenNewlineArrivesInTheSameRead() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        defer { listener.close() }
        Thread.detachNewThread {
            guard let connection = listener.accept() else { return }
            defer { connection.close() }
            _ = try? connection.readLine()
            try? connection.write(response: CLIResponse(message: String(repeating: "x", count: CommandSocket.maximumLineBytes)))
        }
        let reply = try CommandClient.send(CLIRequest(command: ["list"], flags: ["all"]), to: path, timeout: 10)
        #expect(reply.code == .failed && reply.payload == nil)
        #expect(reply.message.contains("8 MiB"))

        var descriptors: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let reader = CommandConnection(descriptor: descriptors[0], timeout: 1)
        let writer = CommandConnection(descriptor: descriptors[1], timeout: 1)
        try writer.write(line: "1234")
        try writer.write(line: "12345")
        #expect(try reader.readLine(limit: 4) == "1234")
        #expect(throws: CLIError.self) { try reader.readLine(limit: 4) }
    }

    @Test func roundTripsARequestAndItsResponse() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        defer { listener.close() }
        serve(listener) { request in
            CLIResponse(code: .ok, message: "saw \(request.command.joined(separator: " "))")
        }
        let response = try CommandClient.send(
            CLIRequest(command: ["record", "status"]), to: path, timeout: 5
        )
        #expect(response.code == .ok)
        #expect(response.message == "saw record status")
    }

    @Test func carriesAPayloadAcrossTheSocket() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        defer { listener.close() }
        serve(listener) { _ in
            (try? CLIResponse.success("listed", ListPayload([])))
                ?? CLIResponse(code: .failed, message: "no")
        }
        let response = try CommandClient.send(CLIRequest(command: ["list"]), to: path, timeout: 5)
        #expect(try response.payload?.decoded(ListPayload.self).count == 0)
    }

    /// A body with newlines in it must not be read as two requests.
    @Test func framingSurvivesEmbeddedNewlines() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        defer { listener.close() }
        serve(listener) { request in
            CLIResponse(code: .ok, message: request.standardInput ?? "")
        }
        let body = "first line\nsecond line\n\nfourth"
        let response = try CommandClient.send(
            CLIRequest(command: ["notes", "set"], standardInput: body), to: path, timeout: 5
        )
        #expect(response.message == body)
    }

    /// Both "no socket at all" and "a socket nothing is serving" have to read as unavailable, so
    /// the CLI can fall back to its read-only path instead of waiting.
    @Test func reportsAClosedAppRatherThanHanging() throws {
        let path = socketPath()
        for stale in [false, true] {
            if stale { FileManager.default.createFile(atPath: path, contents: Data()) }
            do {
                _ = try CommandClient.send(CLIRequest(command: ["list"]), to: path, timeout: 1)
                Issue.record("a socket nobody is serving should not succeed")
            } catch let error as CLIError {
                #expect(error.code == .unavailable)
            }
        }
    }

    /// A socket file a crash left behind is reclaimed; one a live instance is serving is not.
    @Test func reclaimsAStaleSocketButNotALiveOne() throws {
        let path = socketPath()
        let first = try CommandListener(path: path)
        #expect(CommandSocket.isListening(at: path))
        #expect(throws: CLIError.self) { try CommandListener(path: path) }

        first.close()
        #expect(!FileManager.default.fileExists(atPath: path))

        // Leave a plain file where the socket was, as an abrupt termination can.
        FileManager.default.createFile(atPath: path, contents: Data())
        #expect(!CommandSocket.isListening(at: path))
        let second = try CommandListener(path: path)
        defer { second.close() }
        #expect(CommandSocket.isListening(at: path))
    }

    @Test func socketIsReadableOnlyByItsOwner() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        defer { listener.close() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o600)
    }

    /// Truncating an over-long path would silently point the CLI at a different socket.
    @Test func refusesAPathLongerThanSunPath() {
        let long = "/tmp/" + String(repeating: "x", count: CommandSocket.maximumPathLength) + "/cli.sock"
        #expect(throws: CLIError.self) { try CommandSocket.address(for: long) }
        #expect(throws: CLIError.self) { try CommandListener(path: long) }
        #expect(!CommandSocket.isListening(at: long))
    }

    @Test func acceptsAPathExactlyAtTheLimit() throws {
        let padding = CommandSocket.maximumPathLength - "/tmp/.sock".count
        let path = "/tmp/" + String(repeating: "y", count: padding) + ".sock"
        #expect(path.utf8.count == CommandSocket.maximumPathLength)
        let address = try CommandSocket.address(for: path)
        let recovered = withUnsafeBytes(of: address.sun_path) { buffer in
            String(decoding: buffer.prefix(path.utf8.count), as: UTF8.self)
        }
        #expect(recovered == path)
    }

    @Test func acceptReturnsNilOnceTheListenerCloses() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = listener.accept()
            done.signal()
        }
        // Give the accept call a moment to block before closing under it.
        Thread.sleep(forTimeInterval: 0.1)
        listener.close()
        #expect(done.wait(timeout: .now() + 5) == .success)
    }

    /// A CLI client that disconnects before reading a large reply must cause `write` to throw
    /// `CLIError.failed` rather than raising `SIGPIPE` and killing the server process.
    @Test func disconnectedClientDoesNotRaiseSigPipeOnWrite() throws {
        let path = socketPath()
        let listener = try CommandListener(path: path)
        defer { listener.close() }

        let clientClosed = DispatchSemaphore(value: 0)
        let writeFinished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var writeError: CLIError?

        Thread.detachNewThread {
            guard let connection = listener.accept() else {
                writeFinished.signal()
                return
            }
            defer {
                connection.close()
                writeFinished.signal()
            }
            _ = try? connection.readLine()
            _ = clientClosed.wait(timeout: .now() + 5)
            do {
                try connection.write(line: String(repeating: "x", count: 512 * 1024))
            } catch let error as CLIError {
                writeError = error
            } catch {}
        }

        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(client >= 0)
        try CommandSocket.withAddress(path) { pointer, length in
            #expect(Darwin.connect(client, pointer, length) == 0)
        }
        let request = #"{"command":["show"],"flags":["segments"],"positionals":["big"],"values":{}}"# + "\n"
        _ = request.withCString { Darwin.write(client, $0, request.utf8.count) }
        Darwin.close(client)
        clientClosed.signal()

        #expect(writeFinished.wait(timeout: .now() + 5) == .success)
        #expect(writeError?.code == .failed)

        serve(listener) { _ in CLIResponse(code: .ok, message: "still alive") }
        let reply = try CommandClient.send(CLIRequest(command: ["status"]), to: path, timeout: 5)
        #expect(reply.code == .ok)
        #expect(reply.message == "still alive")
    }
}
