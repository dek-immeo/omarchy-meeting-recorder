import Foundation
import ScreenCaptureKit

@main
enum PermissionTests {
    @MainActor
    static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw RecorderError("Permission state did not settle")
    }

    @MainActor
    static func testBatchRouting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let helper = folder.appendingPathComponent("worker")
        let script = """
        #!/bin/sh
        if [ "$1" = "--azure" ]; then
          cat >/dev/null
          case "$4" in
            unavailable) exit 1 ;;
            slow) echo "Transskriberer · Azure"; exec sleep 60 ;;
          esac
        fi
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var attempts = 0
        var notices = 0
        let transcriber = Transcription {
            attempts += 1
            let child = Process()
            child.executableURL = helper
            return child
        }
        func run(_ mode: TranscriptionMode, _ resource: String?, _ key: String = "test-key") async throws -> TranscriptionMode {
            attempts = 0
            notices = 0
            return try await transcriber.run(folder: folder, mode: mode, resource: resource, key: key,
                                             fallback: { _ in notices += 1 },
                                             status: { if $0 == "Transskriberer · Azure" { transcriber.cancel() } })
        }
        var result = try await run(.azure, "available")
        precondition(result == .azure && attempts == 1 && notices == 0)
        result = try await run(.azure, "unavailable")
        precondition(result == .local && attempts == 2 && notices == 1)
        for (resource, key) in [(nil as String?, "test-key"), ("available", "")] {
            result = try await run(.azure, resource, key)
            precondition(result == .local && attempts == 1 && notices == 1)
        }
        result = try await run(.local, "available")
        precondition(result == .local && attempts == 1 && notices == 0)
        do {
            _ = try await run(.azure, "slow")
            preconditionFailure("Cancellation fell through to another worker")
        } catch is CancellationError {
            precondition(attempts == 1 && notices == 0)
        }
    }

    @MainActor
    static func main() async throws {
        try await testBatchRouting()
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "postMeetingMode")
        defer { defaults.set(saved, forKey: "postMeetingMode") }
        defaults.removeObject(forKey: "postMeetingMode")
        let settings = Recorder()
        precondition(settings.mode == .azure && settings.liveProvider == .local)
        settings.mode = .local
        precondition(Recorder().mode == .local)
        settings.liveEnabled = true
        settings.speechEndpoint = "https://example.cognitiveservices.azure.com/"
        settings.speechLanguage = "da-DK"
        for live in TranscriptionMode.allCases {
            for final in TranscriptionMode.allCases {
                settings.liveProvider = live
                settings.mode = final
                settings.azureKey = ""
                precondition(settings.recordingConfigured == (live == .local))
                settings.azureKey = "test-key"
                precondition(settings.recordingConfigured)
                precondition(settings.usesAzureLive == (live == .azure))
            }
        }
        precondition(settings.batchResource == "example")
        settings.speechEndpoint = "example"
        precondition(settings.liveSettings?.endpoint.hasPrefix("wss://example.cognitiveservices.azure.com/stt/") == true)
        settings.speechEndpoint = "https://westeurope.api.cognitive.microsoft.com/"
        settings.regionalResource = ""
        precondition(settings.liveSettings != nil && settings.batchResource == nil && settings.recordingConfigured)
        settings.regionalResource = "example"
        precondition(settings.batchResource == "example" && settings.recordingConfigured)
        settings.speechLanguage = "invalid"
        precondition(!settings.recordingConfigured && settings.batchResource != nil)
        settings.liveEnabled = false
        precondition(settings.recordingConfigured)
        settings.speechEndpoint = "https://example.org/"
        precondition(settings.batchResource == nil && settings.liveSettings == nil && settings.recordingConfigured)

        var missing: CapturePermission? = .microphone
        var requested: [CapturePermission] = []
        var queries = 0
        let denied = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        let first = Recorder(checkPermission: { missing }, requestPermission: { requested.append($0) },
                             availableDisplay: { queries += 1; throw denied })
        for permission in [CapturePermission.microphone, .microphone, .screen, .screen] {
            missing = permission
            first.start()
            try await waitFor { first.phase == .ready }
            precondition(first.permissionIssue == permission && first.started == nil)
        }
        precondition(requested == [.microphone, .screen] && queries == 0)
        missing = nil
        first.start()
        try await waitFor { first.phase == .ready }
        precondition(first.permissionIssue == .screen && queries == 1)
        precondition(CapturePermission.from(NSError(domain: "Other", code: denied.code)) == nil)

        var pending: CheckedContinuation<SCDisplay, Error>?
        let second = Recorder(checkPermission: { nil }, requestPermission: { _ in preconditionFailure() },
                              availableDisplay: { try await withCheckedThrowingContinuation { pending = $0 } })
        second.start()
        try await waitFor { pending != nil }
        let outdated = pending!
        pending = nil
        second.stop()
        precondition(second.phase == .ready)
        second.start()
        try await waitFor { pending != nil }
        outdated.resume(throwing: denied)
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(second.phase == .checking && second.permissionIssue == nil)
        await second.prepareToQuit()
        precondition(second.phase == .ready)
        pending!.resume(throwing: denied)
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(second.phase == .ready && second.permissionIssue == nil)
        print("Denied access, retry, late completion, cancellation and Quit verified.")
    }
}
