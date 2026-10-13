import Foundation

enum JSONValue: Decodable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            self = .array(try container.decode([JSONValue].self))
        }
    }

    var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var doubleValue: Double? {
        guard case let .number(value) = self else { return nil }
        return value
    }

    var intValue: Int? {
        guard let value = doubleValue, value.isFinite else { return nil }
        return Int(exactly: value)
    }

    var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    var objectValue: [String: JSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var arrayValue: [JSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

struct BackendMessage: Decodable, Sendable {
    let values: [String: JSONValue]

    init(values: [String: JSONValue]) {
        self.values = values
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        var values: [String: JSONValue] = [:]
        for key in container.allKeys {
            values[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
        }
        self.values = values
    }

    var event: String { values["event"]?.stringValue ?? "unknown" }
    subscript(key: String) -> JSONValue? { values[key] }

    var errorMessage: String? {
        values["error"]?.objectValue?["message"]?.stringValue
    }
}

struct BackendConfiguration: Sendable {
    let projectRoot: URL
    let pythonURL: URL
    let pythonPath: String

    static func discover() throws -> BackendConfiguration {
        let fileManager = FileManager.default
        var candidates: [URL] = []

        if let override = ProcessInfo.processInfo.environment["MULTI_ASR_PROJECT_ROOT"] {
            candidates.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true))
        if let executable = Bundle.main.executableURL {
            candidates.append(executable.deletingLastPathComponent())
        }

        for candidate in candidates {
            var directory = candidate.standardizedFileURL
            for _ in 0..<8 {
                let python = directory.appending(path: "backend/.venv/bin/python")
                let source = directory.appending(path: "backend/src/multi_asr_backend")
                if fileManager.isExecutableFile(atPath: python.path),
                   fileManager.fileExists(atPath: source.path) {
                    return BackendConfiguration(
                        projectRoot: directory,
                        pythonURL: python,
                        pythonPath: directory.appending(path: "backend/src").path
                    )
                }
                let parent = directory.deletingLastPathComponent()
                if parent == directory { break }
                directory = parent
            }
        }
        throw BackendClientError.configurationMissing
    }
}

enum BackendClientError: LocalizedError, Sendable {
    case configurationMissing
    case invalidJSON(String)
    case processFailed(Int32, String)

    var errorDescription: String? {
        switch self {
        case .configurationMissing:
            return "找不到项目后端。请从项目目录运行，或设置 MULTI_ASR_PROJECT_ROOT。"
        case let .invalidJSON(line):
            return "后端返回了无法解析的数据：\(line)"
        case let .processFailed(status, diagnostic):
            return diagnostic.isEmpty ? "后端进程退出，状态码 \(status)。" : diagnostic
        }
    }
}

final class BackendProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancellationRequested = false
    private var hasFinished = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel {
            DispatchQueue.global(qos: .userInitiated).async {
                if process.isRunning { process.terminate() }
            }
        }
    }

    func detach() {
        lock.lock()
        process = nil
        hasFinished = true
        let waiters = exitWaiters
        exitWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilExit() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if hasFinished {
                lock.unlock()
                continuation.resume()
            } else {
                exitWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let runningProcess = process
        lock.unlock()
        if let runningProcess {
            DispatchQueue.global(qos: .userInitiated).async {
                if runningProcess.isRunning { runningProcess.terminate() }
            }
        }
    }

    var wasCancellationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested
    }
}

struct BackendInvocation: Sendable {
    let events: AsyncThrowingStream<BackendMessage, Error>
    private let processHandle: BackendProcessHandle

    fileprivate init(
        events: AsyncThrowingStream<BackendMessage, Error>,
        processHandle: BackendProcessHandle
    ) {
        self.events = events
        self.processHandle = processHandle
    }

    func cancel() {
        processHandle.cancel()
    }

    func waitUntilExit() async {
        await processHandle.waitUntilExit()
    }
}

struct BackendClient: Sendable {
    let configuration: BackendConfiguration

    init(configuration: BackendConfiguration) {
        self.configuration = configuration
    }

    init() throws {
        configuration = try .discover()
    }

    func events(arguments: [String]) -> AsyncThrowingStream<BackendMessage, Error> {
        start(arguments: arguments).events
    }

    func start(arguments: [String]) -> BackendInvocation {
        let processHandle = BackendProcessHandle()
        let configuration = configuration
        let command = arguments.first
        let stream = AsyncThrowingStream<BackendMessage, Error> { continuation in
            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    processHandle.cancel()
                }
            }
            Task.detached {
                let process = Process()
                let stdout = Pipe()
                let stderr = Pipe()
                var processLaunched = false
                var diagnosticTask: Task<Data, Never>?
                defer { processHandle.detach() }
                do {
                    process.executableURL = configuration.pythonURL
                    process.arguments = ["-m", "multi_asr_backend"] + arguments
                    process.currentDirectoryURL = configuration.projectRoot
                    process.standardOutput = stdout
                    process.standardError = stderr
                    var environment = ProcessInfo.processInfo.environment
                    environment["PYTHONPATH"] = configuration.pythonPath
                    process.environment = environment

                    try process.run()
                    processLaunched = true
                    processHandle.attach(process)
                    diagnosticTask = Task.detached {
                        stderr.fileHandleForReading.readDataToEndOfFile()
                    }

                    let decoder = JSONDecoder()
                    var pending = Data()
                    var receivedProtocolFailure = false
                    var receivedCancellation = false
                    while true {
                        let chunk = stdout.fileHandleForReading.availableData
                        guard !chunk.isEmpty else { break }
                        pending.append(chunk)
                        while let newline = pending.firstIndex(of: 0x0A) {
                            let lineData = pending[..<newline]
                            pending.removeSubrange(...newline)
                            guard !lineData.isEmpty else { continue }
                            do {
                                let message = try decoder.decode(BackendMessage.self, from: lineData)
                                receivedProtocolFailure = receivedProtocolFailure || message.event.hasSuffix(".error")
                                receivedCancellation = receivedCancellation || message.event.hasSuffix(".canceled")
                                continuation.yield(message)
                            } catch {
                                let line = String(decoding: lineData, as: UTF8.self)
                                throw BackendClientError.invalidJSON(line)
                            }
                        }
                    }
                    if !pending.isEmpty {
                        let message = try decoder.decode(BackendMessage.self, from: pending)
                        receivedProtocolFailure = receivedProtocolFailure || message.event.hasSuffix(".error")
                        receivedCancellation = receivedCancellation || message.event.hasSuffix(".canceled")
                        continuation.yield(message)
                    }

                    process.waitUntilExit()
                    let diagnosticData = await diagnosticTask?.value ?? Data()
                    if processHandle.wasCancellationRequested, !receivedCancellation {
                        continuation.yield(
                            BackendMessage(
                                values: [
                                    "protocolVersion": .number(1),
                                    "event": .string(command == "karaoke.render" ? "karaoke.canceled" : "transcription.canceled"),
                                    "reason": .string("user"),
                                ]
                            )
                        )
                        receivedCancellation = true
                    }
                    if process.terminationStatus != 0,
                       !receivedProtocolFailure,
                       !receivedCancellation {
                        let diagnostic = String(decoding: diagnosticData, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        throw BackendClientError.processFailed(process.terminationStatus, diagnostic)
                    }
                    continuation.finish()
                } catch {
                    if processLaunched {
                        processHandle.cancel()
                        let stdoutDrain = Task.detached {
                            while !stdout.fileHandleForReading.availableData.isEmpty {}
                        }
                        process.waitUntilExit()
                        await stdoutDrain.value
                        _ = await diagnosticTask?.value
                    }
                    continuation.finish(throwing: error)
                }
            }
        }
        return BackendInvocation(events: stream, processHandle: processHandle)
    }
}
