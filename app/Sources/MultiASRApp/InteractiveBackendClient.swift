import Foundation

private final class InteractiveProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancellationRequested = false

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel {
            DispatchQueue.global(qos: .userInitiated).async { process.terminate() }
        }
    }

    func detach() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let runningProcess = process
        lock.unlock()
        if let runningProcess {
            DispatchQueue.global(qos: .userInitiated).async { runningProcess.terminate() }
        }
    }

    var wasCancellationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested
    }
}

private final class BackendInputWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.multi-asr.backend-input", qos: .userInitiated)
    private var handle: FileHandle?
    private var isFinished = false

    func attach(_ handle: FileHandle) {
        queue.async {
            guard !self.isFinished else {
                try? handle.close()
                return
            }
            self.handle = handle
        }
    }

    func send(_ payload: Data) {
        queue.async {
            guard !self.isFinished, let handle = self.handle else { return }
            var line = payload
            line.append(0x0A)
            do {
                try handle.write(contentsOf: line)
            } catch {
                self.isFinished = true
                self.handle = nil
                try? handle.close()
            }
        }
    }

    func finish() {
        queue.async {
            self.isFinished = true
            let handle = self.handle
            self.handle = nil
            try? handle?.close()
        }
    }
}

struct InteractiveBackendInvocation: Sendable {
    let events: AsyncThrowingStream<BackendMessage, Error>
    private let processHandle: InteractiveProcessHandle
    private let inputWriter: BackendInputWriter

    fileprivate init(
        events: AsyncThrowingStream<BackendMessage, Error>,
        processHandle: InteractiveProcessHandle,
        inputWriter: BackendInputWriter
    ) {
        self.events = events
        self.processHandle = processHandle
        self.inputWriter = inputWriter
    }

    func sendJSON(_ payload: Data) {
        inputWriter.send(payload)
    }

    func finishInput() {
        inputWriter.finish()
    }

    func cancel() {
        inputWriter.finish()
        processHandle.cancel()
    }
}

extension BackendClient {
    func startInteractive(arguments: [String]) -> InteractiveBackendInvocation {
        let processHandle = InteractiveProcessHandle()
        let inputWriter = BackendInputWriter()
        let configuration = configuration
        let stream = AsyncThrowingStream<BackendMessage, Error> { continuation in
            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    inputWriter.finish()
                    processHandle.cancel()
                }
            }
            Task.detached {
                do {
                    let process = Process()
                    let stdin = Pipe()
                    let stdout = Pipe()
                    let stderr = Pipe()
                    process.executableURL = configuration.pythonURL
                    process.arguments = ["-m", "multi_asr_backend"] + arguments
                    process.currentDirectoryURL = configuration.projectRoot
                    process.standardInput = stdin
                    process.standardOutput = stdout
                    process.standardError = stderr
                    var environment = ProcessInfo.processInfo.environment
                    environment["PYTHONPATH"] = configuration.pythonPath
                    process.environment = environment

                    inputWriter.attach(stdin.fileHandleForWriting)
                    try process.run()
                    processHandle.attach(process)
                    let diagnosticTask = Task.detached {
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
                    inputWriter.finish()
                    processHandle.detach()
                    let diagnosticData = await diagnosticTask.value
                    if processHandle.wasCancellationRequested, !receivedCancellation {
                        continuation.yield(
                            BackendMessage(
                                values: [
                                    "protocolVersion": .number(1),
                                    "event": .string("realtime.canceled"),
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
                    inputWriter.finish()
                    processHandle.detach()
                    continuation.finish(throwing: error)
                }
            }
        }
        return InteractiveBackendInvocation(
            events: stream,
            processHandle: processHandle,
            inputWriter: inputWriter
        )
    }
}
