import Darwin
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
    case metadataTimeout(String)

    var errorDescription: String? {
        switch self {
        case .configurationMissing:
            return "找不到项目后端。请从项目目录运行，或设置 MULTI_ASR_PROJECT_ROOT。"
        case let .invalidJSON(line):
            return "后端返回了无法解析的数据：\(line)"
        case let .processFailed(status, diagnostic):
            return diagnostic.isEmpty ? "后端进程退出，状态码 \(status)。" : diagnostic
        case let .metadataTimeout(command):
            let operation = switch command {
            case "doctor": "运行环境"
            case "model.list": "模型目录"
            default: "媒体信息"
            }
            return "读取\(operation)时后端启动或读取超时。请检查是否有系统提示，然后重试。"
        }
    }
}

final class BackendProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancellationRequested = false
    private var hasFinished = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var metadataTimeoutCommand: String?
    private var metadataDeadline: DispatchWorkItem?
    private var metadataKill: DispatchWorkItem?
    private let metadataTerminationGraceSeconds: TimeInterval?

    init(metadataTerminationGraceSeconds: TimeInterval? = nil) {
        self.metadataTerminationGraceSeconds = metadataTerminationGraceSeconds.map {
            $0.isFinite && $0 > 0 ? $0 : 0.5
        }
    }

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel {
            terminateOwnedProcess(process)
        }
    }

    func detach() {
        lock.lock()
        metadataDeadline?.cancel()
        metadataKill?.cancel()
        metadataDeadline = nil
        metadataKill = nil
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
        // Cleanup after a deadline must not turn that failure into a user cancellation.
        if metadataTimeoutCommand == nil {
            cancellationRequested = true
            metadataDeadline?.cancel()
            metadataDeadline = nil
        }
        let runningProcess = process
        lock.unlock()
        if let runningProcess {
            terminateOwnedProcess(runningProcess)
        }
    }

    private func terminateOwnedProcess(_ process: Process) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak process] in
            guard let self, let process else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.hasFinished, self.process === process, process.isRunning else { return }
            process.terminate()
            if let grace = self.metadataTerminationGraceSeconds {
                self.scheduleMetadataKillLocked(process, after: grace)
            }
        }
    }

    var wasCancellationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested
    }

    var timedOutMetadataCommand: String? {
        lock.lock()
        defer { lock.unlock() }
        return metadataTimeoutCommand
    }

    func scheduleMetadataTimeout(
        for process: Process,
        command: String,
        after timeout: TimeInterval,
        terminationGrace: TimeInterval
    ) {
        let deadline = DispatchWorkItem { [weak self, weak process] in
            guard let self, let process else { return }
            self.expireMetadata(process, command: command, terminationGrace: terminationGrace)
        }
        lock.lock()
        guard !hasFinished, self.process === process, !cancellationRequested else {
            lock.unlock()
            return
        }
        metadataDeadline = deadline
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
    }

    private func expireMetadata(_ process: Process, command: String, terminationGrace: TimeInterval) {
        lock.lock()
        guard !hasFinished, self.process === process, !cancellationRequested,
              metadataTimeoutCommand == nil, process.isRunning else {
            lock.unlock()
            return
        }
        metadataTimeoutCommand = command
        // Check ownership and signal on the same lock boundary as detach/cancel.
        process.terminate()
        scheduleMetadataKillLocked(process, after: terminationGrace)
        lock.unlock()
    }

    // Caller holds lock. Repeated cancellation must not postpone an existing cleanup.
    private func scheduleMetadataKillLocked(_ process: Process, after grace: TimeInterval) {
        guard metadataKill == nil else { return }
        let escalation = DispatchWorkItem { [weak self, weak process] in
            guard let self, let process else { return }
            self.killStoppedMetadataIfStillRunning(process)
        }
        metadataKill = escalation
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace, execute: escalation)
    }

    private func killStoppedMetadataIfStillRunning(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasFinished, self.process === process,
              metadataTimeoutCommand != nil || (cancellationRequested && metadataTerminationGraceSeconds != nil),
              process.isRunning else { return }
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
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
    private let metadataTimeoutSeconds: TimeInterval
    private let metadataTerminationGraceSeconds: TimeInterval
    private static let metadataCommands: Set<String> = ["doctor", "model.list", "file.probe"]

    init(
        configuration: BackendConfiguration,
        metadataTimeoutSeconds: TimeInterval = 15,
        metadataTerminationGraceSeconds: TimeInterval = 0.5
    ) {
        self.configuration = configuration
        self.metadataTimeoutSeconds = metadataTimeoutSeconds.isFinite && metadataTimeoutSeconds > 0 ? metadataTimeoutSeconds : 15
        self.metadataTerminationGraceSeconds = metadataTerminationGraceSeconds.isFinite && metadataTerminationGraceSeconds > 0 ? metadataTerminationGraceSeconds : 0.5
    }

    init() throws {
        self.init(configuration: try .discover())
    }

    func events(arguments: [String]) -> AsyncThrowingStream<BackendMessage, Error> {
        start(arguments: arguments).events
    }

    func start(arguments: [String]) -> BackendInvocation {
        let configuration = configuration
        let command = arguments.first
        let metadataTimeoutSeconds = metadataTimeoutSeconds
        let metadataTerminationGraceSeconds = metadataTerminationGraceSeconds
        let isMetadataCommand = command.map { Self.metadataCommands.contains($0) } ?? false
        let processHandle = BackendProcessHandle(metadataTerminationGraceSeconds: isMetadataCommand ? metadataTerminationGraceSeconds : nil)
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
                    if let command, isMetadataCommand {
                        processHandle.scheduleMetadataTimeout(
                            for: process,
                            command: command,
                            after: metadataTimeoutSeconds,
                            terminationGrace: metadataTerminationGraceSeconds
                        )
                    }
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
                    if let command = processHandle.timedOutMetadataCommand {
                        throw BackendClientError.metadataTimeout(command)
                    }
                    if processHandle.wasCancellationRequested, !receivedCancellation {
                        let isKaraokeCommand = command == "karaoke.export" || command == "karaoke.render"
                        continuation.yield(
                            BackendMessage(
                                values: [
                                    "protocolVersion": .number(1),
                                    "event": .string(isKaraokeCommand ? "karaoke.canceled" : "transcription.canceled"),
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
                    let reportedError: Error
                    if let command = processHandle.timedOutMetadataCommand {
                        reportedError = BackendClientError.metadataTimeout(command)
                    } else {
                        reportedError = error
                    }
                    continuation.finish(throwing: reportedError)
                }
            }
        }
        return BackendInvocation(events: stream, processHandle: processHandle)
    }
}
