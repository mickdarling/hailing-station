import Foundation
import HailProtocol
import Testing

@Suite struct HelloDeviceIdentityTests {
    @Test func installIdentityRoundTripsWithItsKind() throws {
        let hello = HelloInfo(versions: [1], capabilities: [], deviceName: "terminal", deviceKind: "pad",
                              deviceID: UUID())
        #expect(try JSONDecoder().decode(HelloInfo.self, from: JSONEncoder().encode(hello)) == hello)
    }

    @Test func legacyHelloHasNoIdentityAndMalformedIdentityIsRefused() throws {
        let fields = #""versions":[1],"capabilities":[],"deviceName":"terminal""#
        let legacy = try JSONDecoder().decode(HelloInfo.self, from: Data("{\(fields)}".utf8))
        #expect(legacy.deviceID == nil)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(HelloInfo.self, from: Data("{\(fields),\"deviceID\":\"phone\"}".utf8))
        }
    }
}
