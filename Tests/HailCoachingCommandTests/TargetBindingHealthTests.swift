import Foundation
import Testing
@testable import HailDaemonKit
@testable import haild

@Suite struct TargetBindingHealthTests {
    @Test func reboundIsUnhealthyAndMachineReadableWithoutExposingPIDs() throws {
        let file = PolicyFile(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("binding-\(UUID())", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: file.directory) }
        var policy = Policy()
        try policy.allow("tmux:work", binding: "$1@1/%1:123", tier: .open)
        try policy.allow("tmux:stable", binding: "$2@2/%2:456")
        try file.save(policy)
        let health = HealthReport(cli: .init(version: "test", build: nil, hostID: nil), daemon: nil, checks: [])
        var report = PolicyHealthReport(health: health, store: file, live: .init(value: .on, enforced: true))
        #expect(report.healthy)
        report.checkBindings(policy: policy, listing: [
            AdapterTarget(name: "work", binding: "$1@1/%1:999"),
            AdapterTarget(name: "stable", binding: "$2@2/%2:456"),
            AdapterTarget(name: "unknown", binding: "$3@3/%3:789")
        ])
        #expect(!report.healthy)
        let lines = doctorLines(report)
        #expect(lines.contains {
            $0.contains("FAIL") && $0.contains("bindingMismatch") && $0.contains("work open rebound")
        })
        let encoded = try JSONEncoder.hailStatus.encode(report)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["bindingMismatch"] as? [String] == ["tmux:work"])
        let text = try #require(String(bytes: encoded, encoding: .utf8))
        #expect(!text.contains("%1:"))
    }
}
