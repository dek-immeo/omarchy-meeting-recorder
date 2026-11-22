import Foundation

enum TranscriptionMode: String, CaseIterable {
    case local = "På denne Mac"
    case azure = "Azure Speech"
    var filename: String { self == .local ? "Transskription.md" : "Transskription-Azure.md" }
}

enum TranscriptionWorker {
    static var contents: URL { Bundle.main.bundleURL.appendingPathComponent("Contents") }

    static func modelCache() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return support.appendingPathComponent("Meeting Recorder/Models")
    }

    static func process() -> Process {
        let child = Process()
        child.executableURL = contents.appendingPathComponent("Helpers/meeting-transcriber")
        var env = ProcessInfo.processInfo.environment
        env["ORT_DYLIB_PATH"] = contents.appendingPathComponent("Frameworks/libonnxruntime.dylib").path
        child.environment = env
        return child
    }
}

@MainActor
final class Transcription {
    private var process: Process?

    private var cancelled = false
    private let makeProcess: () -> Process

    init(makeProcess: @escaping () -> Process = TranscriptionWorker.process) {
        self.makeProcess = makeProcess
    }

    func cancel() {
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    func run(folder: URL, mode: TranscriptionMode, resource: String?, key: String,
             fallback: (String) -> Void, status: (String) -> Void) async throws -> TranscriptionMode {
        cancelled = false
        func checkCancellation() throws {
            if cancelled || Task.isCancelled { throw CancellationError() }
        }
        try checkCancellation()
        if mode == .azure {
            if let resource, !key.isEmpty {
                do {
                    try await runWorker(folder: folder, mode: .azure, resource: resource, key: key, status: status)
                    try checkCancellation()
                    return .azure
                } catch {
                    try checkCancellation()
                    fallback("Azure Speech kunne ikke fuldføre transskriptionen. " + error.localizedDescription)
                }
            } else {
                fallback("Azure Speech mangler ressourcenavn eller API-nøgle.")
            }
        }
        status("Klargør Parakeet Ultra og Nemotron 3 på denne Mac …")
        do {
            try await runWorker(folder: folder, mode: .local, resource: "", key: "", status: status)
        } catch {
            try checkCancellation()
            throw error
        }
        try checkCancellation()
        return .local
    }

    private func runWorker(folder: URL, mode: TranscriptionMode, resource: String, key: String,
                           status: (String) -> Void) async throws {
        let files = FileManager.default
        let child = makeProcess()
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let secret = Pipe()
        if mode == .azure {
            try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            child.arguments = ["--azure", folder.path, scratch.path, resource]
            child.standardInput = secret
        } else {
            child.arguments = [folder.path, try TranscriptionWorker.modelCache().path]
        }
        defer { if mode == .azure { try? files.removeItem(at: scratch) } }
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        try child.run()
        process = child
        defer {
            if child.isRunning { child.terminate() }
            process = nil
            try? pipe.fileHandleForReading.close()
        }
        if mode == .azure {
            try secret.fileHandleForReading.close()
            try secret.fileHandleForWriting.write(contentsOf: Data(key.utf8))
            try secret.fileHandleForWriting.close()
        }
        try pipe.fileHandleForWriting.close()
        var lastError: String?
        for try await line in pipe.fileHandleForReading.bytes.lines {
            if line.hasPrefix("Transskriptionen blev afbrudt:") { lastError = line }
            if ["Henter ", "Klargør ", "Finder ", "Transskriberer ·"].contains(where: line.hasPrefix) {
                status(line)
            }
        }
        child.waitUntilExit()
        guard child.terminationStatus == 0 else {
            throw RecorderError(lastError ?? "Transskriptionen blev afbrudt. Optagelsen ligger stadig i mødemappen.")
        }
    }
}
