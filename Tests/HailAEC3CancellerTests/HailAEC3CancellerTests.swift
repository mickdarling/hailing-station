import Foundation
@testable import HailAEC3Canceller
import HailCore
import Testing

struct HailAEC3CancellerTests {
    private let rate = 16_000

    @Test func echoOnlyAndDoubleTalk() throws {
        let signal = AEC3TestSignal(rate: rate, seconds: 14, doubleTalk: true)
        let block = rate / 100
        let (output, latency) = try signal.run(captureSizes: [block], renderSizes: [block])
        let echoOnly = (6 * rate)..<(9 * rate)
        let erle = 10 * log10(energy(signal.echo[echoOnly]) / energy(output[echoOnly.mapBounds(by: latency)]))
        let voiced = (10 * rate + rate / 4)..<(13 * rate - rate / 4)
        let gain = nearEndGain(signal.near, output: output, interval: voiced, latency: latency)
        let nearEndLoss = -20 * log10(gain)
        print(String(format: "AEC3 synthetic erle_db=%.2f nearend_loss_db=%.2f", erle, nearEndLoss))
        #expect(erle.isFinite && erle >= 20)
        // 6 dB allows a factor of two in near-end amplitude during sustained double-talk.
        #expect(nearEndLoss.isFinite && nearEndLoss <= 6)
    }

    @Test func delayBecomesAvailableAndReady() throws {
        let signal = AEC3TestSignal(rate: rate, seconds: 3)
        let canceller = AEC3EchoCanceller(calls: AEC3NativeCalls(), executor: aec3Inline)
        #expect(canceller.diagnostics.state == .unconfigured)
        try canceller.configure(format: signal.format)
        #expect(canceller.diagnostics.state == .adapting)
        let block = rate / 100
        var firstReadyAt: Int?
        let input = signal.capture
        for start in stride(from: 0, to: input.count, by: block) {
            let span = start..<(start + block)
            try canceller.render(reference: signal.frame(signal.reference, span: span))
            let result = try canceller.process(capture: signal.frame(input, span: span))
            if result.diagnostics.state == .ready, firstReadyAt == nil { firstReadyAt = start / block * 10 }
            if result.diagnostics.requiresMasking {
                #expect(result.frame.samples.allSatisfy { $0 == 0 })
                #expect(result.diagnostics.coarseERLEDecibels == nil)
            }
        }
        let readyAt = try #require(firstReadyAt)
        let delay = try #require(canceller.diagnostics.estimatedDelayMilliseconds)
        #expect((200...2_000).contains(readyAt))
        #expect((60...100).contains(delay))
        #expect(canceller.diagnostics.state == .ready)
        #expect(canceller.diagnostics.coarseERLEDecibels != nil)
    }

    @Test func registryMasksUntilRegisteredAndLeavesHeadphoneSelectionAlone() {
        var registry = EchoCancellerRegistry()
        let platforms: [EchoPlatform] = [.mac, .iPadAppOnMac]
        let routes: [EchoRouteClass] = [.roomSpeaker, .roomHandsFree, .otherRoomOutput]
        for platform in platforms {
            for route in routes {
                let selection = registry.resolve(platform: platform, route: route)
                guard case .mask(.unregisteredImplementation) = selection else {
                    Issue.record("Room routes need an explicitly registered frame canceller")
                    continue
                }
            }
        }
        AEC3EchoCanceller.register(in: &registry)
        for platform in platforms {
            for route in routes {
                guard case .implementation(.frames(let first)) = registry.resolve(platform: platform, route: route),
                      case .implementation(.frames(let second)) = registry.resolve(platform: platform, route: route)
                else {
                    Issue.record("Registered room routes must resolve to frame cancellers")
                    continue
                }
                #expect(first is AEC3EchoCanceller)
                #expect(first !== second)
            }
            if case .implementation(.frames(let headphones)) =
                registry.resolve(platform: platform, route: .verifiedPrivateHeadphones) {
                #expect(headphones is PassthroughEchoCanceller)
            } else {
                Issue.record("Verified private headphones must resolve to passthrough")
            }
        }
    }

    private func energy(_ samples: ArraySlice<Int16>) -> Double {
        samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    }

    /// Project onto the known voiced source at the declared capture position.
    private func nearEndGain(_ near: [Int16], output: [Int16], interval: Range<Int>, latency: Int) -> Double {
        let cleaned = output[interval.mapBounds(by: latency)]
        return zip(near[interval], cleaned).reduce(0.0) {
            $0 + Double($1.0) * Double($1.1)
        } / energy(near[interval])
    }
}

private extension Range<Int> {
    func mapBounds(by offset: Int) -> Range<Int> { (lowerBound + offset)..<(upperBound + offset) }
}
