import Foundation
import StenoLibrary
import StenoPipeline
import StenoiOSAudio
import Testing
import UIKit
@testable import Steno

@Suite("Microphone permission presentation")
struct MicrophonePermissionPresentationTests {
    @Test("permission status maps to one recoverable action", arguments: [
        (
            RecordPermissionStatus.notDetermined,
            Optional(MicrophonePermissionAction.request)
        ),
        (.denied, Optional(.openSettings)),
        (.authorized, Optional<MicrophonePermissionAction>.none),
    ])
    func permissionAction(
        status: RecordPermissionStatus,
        expected: MicrophonePermissionAction?
    ) {
        #expect(MicrophonePermissionPresentation.action(for: status) == expected)
    }

    @Test("settings action uses the system app-settings URL")
    func settingsURLIsSystemURL() {
        #expect(
            MicrophonePermissionPresentation.settingsURL.absoluteString
                == UIApplication.openSettingsURLString
        )
    }

    @Test("a stop during microphone permission does not finalize or exit preparation")
    @MainActor
    func stopDuringMicrophonePermission() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StenoPermissionTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library.open(at: root)
        let jobStore = try JobStore(layout: library.layout)
        let coordinator = PipelineCoordinator(
            library: library,
            jobStore: jobStore,
            providers: [:],
            locale: Locale(identifier: "de-DE")
        )
        let systemStatus = PermissionStatusSource(.notDetermined)
        let request = ControlledPermissionRequest()
        let model = RecordingModel(
            session: AudioSessionController(),
            microphonePermissionStatus: { systemStatus.value },
            microphonePermissionRequest: { await request.request() }
        )
        model.attach(
            runtime: PipelineRuntime(
                library: library,
                jobStore: jobStore,
                coordinator: coordinator
            ),
            notesSessions: MeetingNotesSessionPool(
                store: MeetingNotesStore(layout: library.layout)
            )
        )

        let start = Task {
            await model.start(
                locale: Locale(identifier: "de-DE"),
                languageWasChosenExplicitly: true
            )
        }
        await request.waitUntilEntered()

        #expect(model.isActive)
        #expect(!model.canStop)
        #expect(await model.stop() == nil)
        #expect(model.state == .preparing)
        #expect(try await library.listMeetings().isEmpty)

        await request.deny()
        await start.value

        #expect(model.microphonePermission == .denied)
        #expect(model.state == .failed(RecordingModel.microphoneDeniedMessage))

        systemStatus.value = .authorized
        model.refreshMicrophonePermission()

        #expect(model.microphonePermission == .authorized)
        #expect(model.state == .idle)
    }

    @Test("readiness permission refresh is read-only and observable")
    @MainActor
    func readinessPermissionRefresh() {
        let systemStatus = PermissionStatusSource(.denied)
        let model = AudioReadinessModel(
            session: AudioSessionController(),
            microphonePermissionStatus: { systemStatus.value }
        )

        #expect(model.permission == .denied)

        systemStatus.value = .authorized
        model.refreshMicrophonePermission()

        #expect(model.permission == .authorized)
    }
}

@MainActor
private final class PermissionStatusSource {
    var value: RecordPermissionStatus

    init(_ value: RecordPermissionStatus) {
        self.value = value
    }
}

private actor ControlledPermissionRequest {
    private var continuation: CheckedContinuation<RecordPermissionStatus, Never>?

    func request() async -> RecordPermissionStatus {
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered() async {
        while continuation == nil {
            await Task.yield()
        }
    }

    func deny() {
        continuation?.resume(returning: .denied)
        continuation = nil
    }
}
