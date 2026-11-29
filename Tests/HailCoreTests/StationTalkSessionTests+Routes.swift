import Foundation
import Testing
@testable import HailCore

extension StationTalkSessionTests {
    @Test func routeActivationWithoutInputsThrowsNoSelectableInput() async {
        let backend = FakeAudioSessionBackend(inputs: [])
        let routes = AudioRouteModel(controller: ManagedAudioSession(backend: backend))
        await #expect(throws: AudioInputSelectionError.noSelectableInput) {
            try await routes.activate()
        }
    }

    @Test func routeModelHasNoTalkResourceAccessorOrMutableObserverSlot() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Apps/Hail-iOS")
        let routes = try String(contentsOf: app.appendingPathComponent("AudioRouteModel.swift"), encoding: .utf8)
        var lexer = StopReferenceLexer(routes)
        let tokens = Set(try lexer.tokens())
        #expect(tokens.isDisjoint(with: ["StationTalkSession", "TranscriptionResources", "AudioCapturing",
                                         "Transcriber", "capture", "transcriber", "shellTalk", "resources",
                                         "installSceneCleanup", "removeSceneCleanup"]))
        let root = try String(contentsOf: app.appendingPathComponent("RootView.swift"), encoding: .utf8)
        #expect(root.contains("stationRoot.sharingTalkSession(talkSession)"))
        var rootLexer = StopReferenceLexer(root)
        var release = StopReferenceLexer("""
            await talkSession.cleanUpScene {
                await audioRoutes.sceneBecameInactive {
                    scenePhaseRevision == revision && !connections.ambientStreaming
                }
            }
            """)
        let rootTokens = try rootLexer.tokens().joined(separator: " ")
        let releaseTokens = try release.tokens().joined(separator: " ")
        #expect(rootTokens.contains(releaseTokens))
    }
}
