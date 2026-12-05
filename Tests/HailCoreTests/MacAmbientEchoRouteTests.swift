import Foundation
import Testing
@testable import HailCore
#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

@MainActor
@Suite struct MacAmbientEchoRouteTests {
    @Test func iPadOnMacRequiresAUniquePositiveSpeakerAfterActivation() {
        #expect(MacAmbientEchoRoute.iPadOutput(isAppOnMac: true, activated: true, builtInSpeakers: [true])
                == .roomSpeaker)
        #expect(MacAmbientEchoRoute.iPadOutput(isAppOnMac: false, activated: true, builtInSpeakers: [true])
                == .unknown)
        #expect(MacAmbientEchoRoute.iPadOutput(isAppOnMac: true, activated: false, builtInSpeakers: [true])
                == .unknown)
        for outputs in [[], [false], [true, false], [true, true]] {
            #expect(MacAmbientEchoRoute.iPadOutput(isAppOnMac: true, activated: true, builtInSpeakers: outputs)
                    == .unknown)
        }
    }

    @Test func iPadOnMacRouteChangeInvalidatesQualificationEvenIfTheNewDescriptionIsTheSame() {
        let center = NotificationCenter()
        let event = Notification.Name("syntheticPadOnMacRouteChanged")
        let observer = MacAmbientEchoRoute.notification(event, object: nil, center: center)
        let route = MacAmbientEchoRoute(observers: [observer], qualify: {
            MacAmbientEchoRoute.iPadOutput(isAppOnMac: true, activated: true, builtInSpeakers: [true])
        })
        #expect(route.output == .roomSpeaker)
        center.post(name: event, object: nil)
        #expect(route.output == .unknown)
        center.post(name: event, object: nil)
    }

    #if os(macOS)
    @Test func nativeEvidenceRequiresPositiveAndUnmixedOutputTerminals() {
        let hal = SyntheticHAL()
        for (transport, terminals, expected) in [
            (kAudioDeviceTransportTypeBuiltIn, [kAudioStreamTerminalTypeSpeaker], EchoRouteClass.roomSpeaker),
            (kAudioDeviceTransportTypeUSB, [kAudioStreamTerminalTypeHeadphones], .verifiedPrivateHeadphones),
            (kAudioDeviceTransportTypeBluetooth, [kAudioStreamTerminalTypeHeadphones], .verifiedPrivateHeadphones),
            (kAudioDeviceTransportTypeBluetooth, [kAudioStreamTerminalTypeUnknown], .unknown),
            (kAudioDeviceTransportTypeUSB, [kAudioStreamTerminalTypeUnknown], .unknown),
            (kAudioDeviceTransportTypeUSB, [kAudioStreamTerminalTypeSpeaker], .unknown),
            (kAudioDeviceTransportTypeBuiltIn, [kAudioStreamTerminalTypeSpeaker, kAudioStreamTerminalTypeHeadphones],
             .unknown),
            (kAudioDeviceTransportTypeBuiltIn, [], .unknown),
            (kAudioDeviceTransportTypeAggregate, [kAudioStreamTerminalTypeHeadphones], .unknown)
        ] {
            hal.transport = transport
            hal.terminals = terminals
            #expect((MacAmbientEchoRoute.NativeEvidence.read(device: hal.device, using: hal.reader)?.output
                     ?? .unknown) == expected)
        }
    }

    @Test(arguments: [kAudioDevicePropertyJackIsConnected, kAudioDevicePropertyDataSource])
    func sameDeviceJackOrDataSourceChangeInvalidatesQualification(selector: UInt32) {
        let hal = SyntheticHAL()
        let controls = MacAmbientEchoRoute.routeControls(channels: 2) {
            $0.mSelector == selector && $0.mScope == kAudioObjectPropertyScopeOutput && $0.mElement == 2
        }
        #expect(controls.count == 1)
        let route = MacAmbientEchoRoute(observers: controls.map { hal.observe(selector: $0.mSelector) }, qualify: {
            MacAmbientEchoRoute.NativeEvidence.read(device: hal.device, using: hal.reader)?.output ?? .unknown
        })
        #expect(route.output == .roomSpeaker)
        hal.handlers[selector]?()
        #expect(route.output == .unknown)
        #expect(MacAmbientEchoRoute.NativeEvidence.read(device: hal.device, using: hal.reader)?.output == .roomSpeaker)
    }

    @Test(arguments: [UInt32(0), 1], [false, true])
    func initialQualificationChecksJack(_ value: UInt32, headphones: Bool) throws {
        let hal = SyntheticHAL()
        if headphones { hal.terminals = [kAudioStreamTerminalTypeHeadphones] }
        let evidence = try #require(MacAmbientEchoRoute.NativeEvidence.read(device: hal.device, using: hal.reader))
        let selector = kAudioDevicePropertyJackIsConnected
        let jacks = MacAmbientEchoRoute.routeControls(channels: 1) { $0.mSelector == selector }
        let output = MacAmbientEchoRoute.qualifyJacks(evidence.output, controls: jacks) { _ in value }
        let expected: EchoRouteClass = headphones ? .verifiedPrivateHeadphones : .roomSpeaker
        #expect(output == ((value == 1) == headphones ? expected : .unknown))
    }

    @Test func outputUnitRebindingWithTheSameFormatRetiresTheOldQualification() {
        let hal = SyntheticHAL()
        let currentDevice = kAudioOutputUnitProperty_CurrentDevice
        func qualify() -> MacAmbientEchoRoute {
            MacAmbientEchoRoute.nativeQualification(
                binding: ({ hal.device }, hal.observe(selector: currentDevice)),
                observers: [], qualify: { device, _ in
                    MacAmbientEchoRoute.NativeEvidence.read(device: device, using: hal.reader)?.output ?? .unknown
                }
            )
        }
        let original = qualify()
        #expect(original.output == .roomSpeaker)
        // Only the output unit binding changes. No default-device, format or engine notification is sent.
        hal.device += 1
        hal.handlers[currentDevice]?()
        #expect(original.output == .unknown)
        let rebound = qualify()
        #expect(rebound.output == .roomSpeaker)
    }

    @Test func initialSelectedDataSourceMustBeKnownAndUnmixed() {
        let selector = kAudioDevicePropertyDataSource
        let controls = MacAmbientEchoRoute.routeControls(channels: 2) {
            $0.mSelector == selector && $0.mScope == kAudioObjectPropertyScopeOutput && $0.mElement > 0
        }
        let internalSpeaker: UInt32 = 0x6973_706b // 'ispk'
        let headphones: UInt32 = 0x6864_706e // 'hdpn'
        for (selected, expected) in [
            ([internalSpeaker, internalSpeaker], EchoRouteClass.roomSpeaker),
            ([headphones, headphones], .unknown),
            ([headphones, internalSpeaker], .unknown),
            ([headphones, 0], .unknown)
        ] {
            let route = MacAmbientEchoRoute(observers: [], qualify: {
                MacAmbientEchoDataSources.qualify(.roomSpeaker, controls: controls) { address in
                    MacAmbientEchoDataSources.classify(selected[Int(address.mElement) - 1], kind: nil, builtIn: true)
                }
            })
            #expect(route.output == expected)
        }
    }

    @Test func controlAddedDuringQualificationInvalidatesThenAppearsInFreshQualification() {
        let hal = SyntheticHAL()
        let list = kAudioObjectPropertyControlList
        let dataSource = kAudioDevicePropertyDataSource
        var added = false
        func qualify() -> MacAmbientEchoRoute {
            MacAmbientEchoRoute(observers: [], qualifyWithObservers: { install in
                try MacAmbientEchoRoute.qualifyControls(channels: { 2 }, register: { address in
                    try install(hal.observe(selector: address.mSelector))
                }, exists: { address in
                    #expect(hal.handlers[list] != nil)
                    #expect(hal.handlers[kAudioDevicePropertyStreamConfiguration] != nil)
                    return added && address.mSelector == dataSource
                        && address.mScope == kAudioObjectPropertyScopeOutput && address.mElement == 2
                }, qualify: { controls in
                    if !added {
                        #expect(controls.isEmpty)
                        added = true
                        hal.handlers[list]?()
                    } else {
                        #expect(controls.count == 1)
                        #expect(hal.handlers[dataSource] != nil)
                    }
                    return MacAmbientEchoDataSources.qualify(.roomSpeaker, controls: controls) { _ in
                        .verifiedPrivateHeadphones
                    }
                })
            })
        }
        #expect(qualify().output == .unknown)
        #expect(qualify().output == .unknown)
    }
    #endif
}

#if os(macOS)
@MainActor
private final class SyntheticHAL {
    var device: AudioObjectID = 19
    var transport = kAudioDeviceTransportTypeBuiltIn
    var terminals = [kAudioStreamTerminalTypeSpeaker]
    var handlers: [UInt32: @Sendable () -> Void] = [:]

    var reader: MacCoachingDeviceReader {
        MacCoachingDeviceReader(scalar: { [self] object, property in
            switch property {
            case kAudioDevicePropertyDeviceIsAlive: 1
            case kAudioObjectPropertyClass: kAudioDeviceClassID
            case kAudioDevicePropertyTransportType: transport
            case kAudioStreamPropertyDirection: 0
            case kAudioStreamPropertyTerminalType: terminals[Int(object) - 100]
            default: nil
            }
        }, uid: { _ in "synthetic-output" }, outputs: { [self] _ in terminals.indices.map { UInt32(100 + $0) } })
    }

    func observe(selector: UInt32) -> MacAmbientEchoRoute.Observe {
        { [weak self] handler in
            self?.handlers[selector] = handler
            return { [weak self] in self?.handlers[selector] = nil }
        }
    }
}
#endif
