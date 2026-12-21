import Foundation

/// One accept loop and a bounded number of independent clients. POSIX accept, read and write
/// can block indefinitely on a peer, so they run on dispatch threads, never on MainActor or
/// the cooperative executor. The listener backlog supplies backpressure at capacity.
public final class CommandService: @unchecked Sendable {
    public typealias Handler = @Sendable (CLIRequest) async -> CLIResponse
    public var path: String { listener.path }

    private let listener: CommandListener
    private let handler: Handler
    private let maximumConnections: Int
    private let lock = NSCondition()
    private var stopped = false
    private var clients: [ObjectIdentifier: (CommandConnection, Task<Void, Never>)] = [:]

    public init(path: String, maximumConnections: Int = 8, handler: @escaping Handler) throws {
        listener = try CommandListener(path: path)
        self.maximumConnections = max(1, maximumConnections)
        self.handler = handler
        DispatchQueue.global(qos: .utility).async { self.acceptClients() }
    }

    var activeConnections: Int { lock.withLock { clients.count } }

    public func stop() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            guard !stopped else { return [] }
            stopped = true
            lock.broadcast()
            // Wake blocked reads/writes. Only the serving task closes its descriptor, after
            // removal under the same lock, so shutdown cannot race descriptor reuse.
            for (connection, _) in clients.values { connection.interrupt() }
            return clients.values.map(\.1)
        }
        listener.close()
        for task in tasks { task.cancel() }
    }

    private func acceptClients() {
        while lock.withLock({
            while !stopped && clients.count >= maximumConnections { lock.wait() }
            return !stopped
        }) {
            guard let connection = listener.accept() else { return }
            let id = ObjectIdentifier(connection)
            lock.withLock {
                guard !stopped else { connection.close(); return }
                let task = Task.detached(priority: .utility) { [self] in
                    await serve(connection)
                    lock.withLock {
                        clients[id] = nil
                        lock.signal()
                    }
                    connection.close()
                }
                clients[id] = (connection, task)
            }
        }
    }

    private func io<T>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    private func serve(_ connection: CommandConnection) async {
        let response: CLIResponse
        do {
            guard let line = try await io({ try connection.readLine() }), !Task.isCancelled else { return }
            let request = try JSONDecoder().decode(CLIRequest.self, from: Data(line.utf8))
            response = await handler(request)
        } catch is DecodingError {
            response = CLIResponse(code: .usage, message: "That request could not be read.")
        } catch {
            response = CLIResponse.failure(error)
        }
        guard !Task.isCancelled else { return }
        try? await io { try connection.write(response: response) }
    }
}
