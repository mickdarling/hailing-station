import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct HerdrProtocolTests {
    @Test func herdrNDJSONFramesPartialUTF8AndIgnoresTrailingBytes() throws {
        let request = HerdrRequest(method: .read)
        let body = #"{"id":"\#(request.id)","result":{"type":"pane_read","read":{"pane_id":"w1:p2","text":"é"}}}"#
        let bytes = Array(body.utf8)
        let index = try #require(bytes.firstIndex(of: 0xC3))
        var frame = HerdrLine()
        #expect(try frame.append(Data(bytes[...index])) == nil)
        #expect(try frame.append(Data(bytes[(index + 1)...])) == nil)
        let line = try #require(try frame.append(Data("\nignored".utf8)))
        #expect(try request.decode(line).read?.text == "é")
    }

    @Test func herdrNDJSONRejectsOversizeLines() throws {
        var frame = HerdrLine(limit: 5)
        #expect(try frame.append(Data("1234".utf8)) == nil)
        #expect(throws: HerdrFailure.oversizeLine) { try frame.append(Data("56\n".utf8)) }

        var exact = HerdrLine(limit: 5)
        #expect(try exact.append(Data("12345\n".utf8)) == Data("12345".utf8))
        let text = String(repeating: "x", count: HerdrLine.maxBytes)
        let request = HerdrRequest(method: .prompt, params: .init(text: text))
        #expect(throws: HerdrFailure.oversizeLine) { try request.encodeLine() }
    }

    @Test func herdrNDJSONRejectsMalformedOrUncorrelatedResponses() throws {
        let request = HerdrRequest(method: .list)
        for body in [
            "{",
            #"{"id":"different","result":{"type":"agent_list","agents":[]}}"#,
            #"{"id":"\#(request.id)","result":{"type":"ok"}}"#,
            #"{"id":"\#(request.id)","result":{"type":"agent_list"},"error":{"code":"agent_not_found"}}"#
        ] {
            var frame = HerdrLine()
            let line = try #require(try frame.append(Data((body + "\n").utf8)))
            #expect(throws: HerdrFailure.malformedLine) { try request.decode(line) }
        }
    }

    @Test func herdrNDJSONEncodesExactRequestShape() throws {
        let request = HerdrRequest(method: .prompt, params: .init(target: "w1:p2", text: "synthetic prompt"))
        let line = try request.encodeLine()
        #expect(line.last == 10)
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.dropLast())) as? [String: Any])
        #expect(Set(object.keys) == ["id", "method", "params"])
        #expect(object["id"] as? String == request.id)
        #expect(object["method"] as? String == "agent.prompt")
        #expect(object["params"] as? [String: String] == ["target": "w1:p2", "text": "synthetic prompt"])
        let list = try HerdrRequest(method: .list).encodeLine()
        let listObject = try #require(JSONSerialization.jsonObject(with: Data(list.dropLast())) as? [String: Any])
        #expect(listObject["params"] as? [String: String] == [:])
    }
}
