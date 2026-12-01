import Foundation

protocol HerdrTransport: Sendable {
    var timeout: Duration { get }

    /// One RPC per connection. A mutation must send its first bytes inside launch, after checking the endpoint.
    func exchange(
        _ request: HerdrRequest, matching endpoint: HerdrSocketIdentity?, deadline: ContinuousClock.Instant,
        launch: CommandLaunch?
    ) async throws -> HerdrReply
}

struct HerdrReply: Sendable {
    let line: Data
    let endpoint: HerdrSocketIdentity
}

struct HerdrRequest: Encodable, Sendable {
    enum Method: String, Encodable, Sendable {
        case list = "agent.list"
        case get = "agent.get"
        case prompt = "agent.prompt"
        case sendKeys = "agent.send_keys"
        case read = "agent.read"

        var resultType: HerdrResult.Kind {
            switch self {
            case .list: .agentList
            case .get: .agentInfo
            case .prompt: .agentPrompted
            case .sendKeys: .ok
            case .read: .paneRead
            }
        }
    }

    enum ReadSource: String, Encodable, Sendable {
        case recentUnwrapped = "recent_unwrapped"
        case visible
    }

    struct Parameters: Encodable, Sendable, Equatable {
        var target: String?
        var text: String?
        var keys: [String]?
        var source: ReadSource?
    }

    let id = UUID().uuidString
    let method: Method
    var params = Parameters()

    func encodeLine() throws -> Data {
        guard var line = try? JSONEncoder().encode(self) else { throw HerdrFailure.malformedLine }
        guard line.count <= HerdrLine.maxBytes else { throw HerdrFailure.oversizeLine }
        line.append(10)
        return line
    }

    func decode(_ line: Data) throws -> HerdrResult {
        guard let response = try? JSONDecoder().decode(HerdrResponse.self, from: line),
              response.id == id else { throw HerdrFailure.malformedLine }
        if let failure = response.error, response.result == nil { throw HerdrFailure(remoteCode: failure.code) }
        guard response.error == nil, let result = response.result, result.type == method.resultType else {
            throw HerdrFailure.malformedLine
        }
        return result
    }
}

private struct HerdrResponse: Decodable {
    struct Failure: Decodable {
        let code: String
    }

    let id: String
    let result: HerdrResult?
    let error: Failure?
}

struct HerdrResult: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case agentList = "agent_list"
        case agentInfo = "agent_info"
        case agentPrompted = "agent_prompted"
        case paneRead = "pane_read"
        case ok
    }

    struct Read: Decodable, Sendable {
        let paneID: String
        let text: String

        enum CodingKeys: String, CodingKey {
            case paneID = "pane_id"
            case text
        }
    }

    let type: Kind
    let agents: [HerdrAgent]?
    let agent: HerdrAgent?
    let read: Read?
}

struct HerdrAgent: Decodable, Sendable {
    let paneID: String
    let terminalID: String
    let agent: String?
    let status: String

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case terminalID = "terminal_id"
        case agent
        case status = "agent_status"
    }

    var binding: String? {
        guard !terminalID.isEmpty, !terminalID.contains("|"),
              let agent, !agent.isEmpty else { return nil }
        return "\(terminalID)|\(agent)"
    }

    static func verified(_ agent: Self?, target: String, binding: String?) throws -> Self {
        guard let agent else { throw HerdrFailure.malformedLine }
        guard agent.paneID == target, let observed = agent.binding else { throw HerdrFailure.agentNotFound }
        if let binding, !observed.utf8.elementsEqual(binding.utf8) { throw HerdrFailure.bindingChanged }
        return agent
    }
}

/// Only fixed tokens cross the error and logging boundaries. Herdr's error message can contain input.
enum HerdrFailure: String, Error, Sendable, CustomStringConvertible {
    case unsafePath = "unsafe_socket_path"
    case socketChanged = "socket_changed"
    case socketUnavailable = "socket_unavailable"
    case admissionRequired = "operation_bearing_admission_required"
    case timedOut = "socket_timeout"
    case ioFailed = "socket_io_failed"
    case oversizeLine = "oversize_line"
    case malformedLine = "malformed_line"
    case agentBlocked = "agent_blocked"
    case agentNotIdle = "agent_not_idle"
    case agentNotFound = "agent_not_found"
    case agentNotReady = "agent_not_ready"
    case remoteRefused = "remote_refused"
    case bindingChanged = "binding_changed"
    case deliveryIntegrityFailed = "delivery_integrity_failed"

    var description: String { rawValue }

    init(remoteCode: String) {
        switch remoteCode {
        case "agent_blocked": self = .agentBlocked
        case "agent_not_idle": self = .agentNotIdle
        case "agent_not_found": self = .agentNotFound
        case "agent_not_ready": self = .agentNotReady
        default: self = .remoteRefused
        }
    }
}

/// A connection has one response. The buffer excludes the LF delimiter and bytes past it.
struct HerdrLine {
    static let maxBytes = 1_048_576

    private let limit: Int
    private var bytes = Data()

    init(limit: Int = Self.maxBytes) { self.limit = limit }

    mutating func append(_ chunk: Data) throws -> Data? {
        let newline = chunk.firstIndex(of: 10)
        let prefix = chunk.prefix(upTo: newline ?? chunk.endIndex)
        guard prefix.count <= limit - bytes.count else { throw HerdrFailure.oversizeLine }
        bytes.append(contentsOf: prefix)
        return newline == nil ? nil : bytes
    }
}
