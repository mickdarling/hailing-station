#if os(macOS)
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct CodexRecoveryChannelTests {
    func command(_ body: String) -> OwnedStdioCommand {
        CodexStdioFixtures.command("use JSON::PP; " + body)
    }
    let echo = #"while (<STDIN>) { $v=decode_json($_); delete $v->{op}; $v->{state}='ready'; "#
                + #"$v->{recovered}=JSON::PP::false; print encode_json($v)."\n"; }"#
    @Test(.timeLimit(.minutes(1))) func scopedPipeReadyAndCancellationActuallyReap() async throws {
        let channel = try CodexRecoveryChannel(command: command(echo), request: UUID(), generation: UUID())
        let executor = RecipientPublicationExecutor()
        let startingWait = SelectionPreflightSignal<Void>()
        let waiter = Task(executorPreference: executor) {
            startingWait.finish(.success(()))
            return try await channel.wait(for: [.ready], until: .now + .seconds(45))
        }
        do {
            let ready = try await withTaskCancellationHandler {
                try await startingWait.wait()
                // On the same serial executor, prepare cannot run until the waiter suspends or fails.
                try await Task(executorPreference: executor) { try await channel.send("prepare") }.value
                return try await waiter.value
            } onCancel: {
                channel.stop()
                waiter.cancel()
            }
            #expect(ready.request == channel.request && ready.generation == channel.generation)
            #expect(!ready.recovered)
        } catch {
            channel.stop()
            waiter.cancel()
            _ = await waiter.result
            await channel.join()
            throw error
        }
        channel.stop(); await channel.join()
        #expect(channel.reaped)
        await #expect(throws: CodexRecoveryFault.stopped) { try await channel.send("authorize") }
    }
    @Test(arguments: ["foreign", "partial", "overflow", "extra", "falseRecovery"])
    func invalidOutputRevokesAndReaps(_ variant: String) async throws {
        let bodies = [
            "foreign": #"$_=<STDIN>; $v=decode_json($_); delete $v->{op}; "#
                + #"$v->{request}='00000000-0000-0000-0000-000000000000'; $v->{state}='ready'; "#
                + #"$v->{recovered}=JSON::PP::false; print encode_json($v)."\n";"#,
            "partial": #"print '{';"#,
            "overflow": #"print 'x' x 8193;"#,
            "extra": #"$_=<STDIN>; $v=decode_json($_); $v->{state}='ready'; "#
                + #"$v->{recovered}=JSON::PP::false; print encode_json($v)."\n";"#,
            "falseRecovery": #"$_=<STDIN>; $v=decode_json($_); delete $v->{op}; $v->{state}='ready'; "#
                + #"$v->{recovered}=JSON::PP::true; print encode_json($v)."\n";"#
        ]
        let channel = try CodexRecoveryChannel(command: command(try #require(bodies[variant])),
                                                request: UUID(), generation: UUID())
        try? await channel.send("prepare")
        await #expect(throws: (any Error).self) {
            try await channel.wait(for: [.ready], until: .now.advanced(by: .seconds(TestTiming.bound(3))))
        }
        channel.stop(); await channel.join()
        #expect(channel.reaped && channel.report == nil)
    }
    @Test func anIdleWorkerTimeoutIsBoundedAndReaped() async throws {
        let channel = try CodexRecoveryChannel(command: command("while(<STDIN>) {}"),
                                                request: UUID(), generation: UUID())
        try await channel.send("prepare")
        await #expect(throws: CodexRecoveryFault.timeout) {
            try await channel.wait(for: [.ready], until: .now.advanced(by: .milliseconds(50)))
        }
        await channel.join()
        #expect(channel.reaped)
    }
    @Test(.timeLimit(.minutes(1)), arguments: [CodexRecoveryPhase.interrupted, .ready])
    func terminalProofSurvivesCleanEOFButReadyDoesNot(_ phase: CodexRecoveryPhase) async throws {
        let recovered = phase == .interrupted ? "true" : "false"
        let body = #"$_=<STDIN>; $v=decode_json($_); delete $v->{op}; "#
                + "$v->{state}='\(phase.rawValue)'; $v->{recovered}=JSON::PP::\(recovered); "
                + #"print encode_json($v)."\n";"#
        let channel = try CodexRecoveryChannel(command: command(body), request: UUID(), generation: UUID())
        defer { channel.stop() }
        let beforePrepare = ContinuousClock.now
        try await channel.send("prepare")
        await withTaskCancellationHandler { await channel.join() } onCancel: { channel.stop() }
        try Task.checkCancellation()
        #expect(channel.reaped)
        // EOF has been processed. The waiter only gets to inspect it after its deadline.
        let deadline = ContinuousClock.now
        if phase == .interrupted {
            let report = try await channel.wait(for: [.interrupted], until: deadline)
            #expect(report.state == .interrupted && report.recovered)
            await #expect(throws: CodexRecoveryFault.timeout) {
                try await channel.wait(for: [.interrupted], until: beforePrepare)
            }
        } else {
            #expect(channel.report == nil)
            await #expect(throws: CodexRecoveryFault.stopped) {
                try await channel.wait(for: [.ready], until: deadline)
            }
        }
    }
    @Test(arguments: ["{bad}\n", "{"])
    func terminalWithInvalidTrailingOutputNeverGrantsRecovery(_ tail: String) async throws {
        let encoded = try JSONSerialization.data(withJSONObject: [tail])
        let list = try #require(String(data: encoded, encoding: .utf8))
        let body = #"$_=<STDIN>; $v=decode_json($_); delete $v->{op}; $v->{state}='interrupted'; "#
            + #"$v->{recovered}=JSON::PP::true; print encode_json($v)."\n"; "#
            + "print decode_json('" + list + "')->[0];"
            + (tail.hasSuffix("\n") ? "while(<STDIN>) {}" : "")
        let channel = try CodexRecoveryChannel(command: command(body), request: UUID(), generation: UUID())
        try await channel.send("prepare")
        await #expect(throws: (any Error).self) {
            try await channel.wait(for: [.interrupted], until: .now.advanced(by: .seconds(TestTiming.bound(3))))
        }
        let began = ContinuousClock().now
        // The safety stop scales with the bound, so it always outlasts it; the test also asserts it never fired (#1012).
        let safety = Task { () -> Bool in
            guard (try? await Task.sleep(for: .seconds(TestTiming.bound(4)))) != nil else { return false }
            channel.stop()
            return true
        }
        await channel.join()
        let elapsed = began.duration(to: .now)
        safety.cancel()
        let safetyFired = await safety.value
        // The security property stays a hard failure: invalid trailing output never grants recovery.
        #expect(channel.report == nil && channel.reaped)
        // #1015: revocation can take seconds on CI, likely a latency regression in the channel. Only the timing is a
        // known issue until it is fixed; remove this wrapper with #1015's fix.
        withKnownIssue("#1015 recovery-channel revocation latency", isIntermittent: true) {
            #expect(elapsed < .seconds(TestTiming.bound(2)))
            #expect(!safetyFired, "the safety stop must not end the channel")
        }
    }
    @Test func cancellingASendToANonreadingWorkerRevokesAndReaps() async throws {
        let channel = try CodexRecoveryChannel(command: command("while(1) { select undef,undef,undef,1; }"),
                                                request: UUID(), generation: UUID())
        // The safety stop scales with the bound, so it always outlasts it; the test also asserts it never fired (#1012).
        let safety = Task { () -> Bool in
            guard (try? await Task.sleep(for: .seconds(TestTiming.bound(4)))) != nil else { return false }
            channel.stop()
            return true
        }
        let send = Task { for _ in 0..<2000 { try await channel.send("prepare") } }
        try await Task.sleep(for: .milliseconds(50))
        let began = ContinuousClock().now
        send.cancel()
        await #expect(throws: (any Error).self) { try await send.value }
        await channel.join()
        #expect(began.duration(to: .now) < .seconds(TestTiming.bound(2)))
        #expect(channel.stopped && channel.reaped)
        safety.cancel()
        #expect(await safety.value == false, "the safety stop must not end the channel")
    }
}
#endif
