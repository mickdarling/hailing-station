// Daemon options and composition form one review boundary; ambient options grew past the limit with #552.
// swiftlint:disable file_length
import Dispatch
import Foundation
import Synchronization

public enum ConnectionProbeDaemon {
    /// Signal ownership and the two coordinated listeners from `compose`.
    public static func run(
        host: HailHost, arguments: [String], hostName: String,
        log: @escaping @Sendable (WebSocketListenerEvent) -> Void
    ) async throws {
        // One writer per audit directory: a second `AuditLog` on the same day's file is refused `inUse`.
        let audit = AuditLog(directory: AuditHistory.standard().directory)
        let (listener, replyEndpoint) = try await compose(
            try runtimeOptions(arguments), host: host, hostName: hostName,
            audit: audit, log: log
        )
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
        let interruption = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
        // The first signal stops gracefully (bounded by the ambient shutdown grace); a second exits at once.
        let signalled = Mutex(false)
        for (source, name) in [(termination, "SIGTERM"), (interruption, "SIGINT")] {
            source.setEventHandler {
                let again = signalled.withLock { seen in
                    defer { seen = true }
                    return seen
                }
                if again { exit(1) }
                Task {
                    await replyEndpoint?.stop()
                    await listener.stop(reason: name)
                }
            }
        }
        termination.resume()
        interruption.resume()
        defer {
            termination.cancel()
            interruption.cancel()
        }
        try await serve(listener, replyEndpoint: replyEndpoint, host: host, audit: audit)
    }

    private static func serve(
        _ listener: WebSocketListener, replyEndpoint: LocalReplyEndpoint?, host: HailHost, audit: AuditLog
    ) async throws {
        do {
            _ = try await listener.start()
            try await replyEndpoint?.start()
            #if os(macOS)
            let control = try replyEndpoint.map { _ in
                try LocalTargetControl.start(host: host, file: .standard(), audit: audit)
            }
            defer { control?.cancel() }
            #endif
            await listener.waitUntilStopped()
            await replyEndpoint?.stop()
        } catch {
            await replyEndpoint?.stop()
            await listener.stop(reason: "startup failed")
            throw error
        }
    }

    private static func runtimeOptions(_ arguments: [String]) throws -> Options {
        var parsed = try options(arguments)
        #if os(macOS)
        if parsed.ambient != nil { parsed.ambient?.dictationBundleIDs = DictationBundles.load() }
        #endif
        return parsed
    }

    struct Options {
        var address: String
        var port: UInt16
        var authorizer: any HostSessionAuthorizing
        var personalTerminal: URL?
        /// `--single-terminal-reply-fallback`: a single-phone demo bridge, only with `--personal-terminal`.
        var singleTerminalReplyFallback = false
        /// `--ambient-rightyo` and `--ambient-rightyo-config` (#203, #327): both or none, only with
        /// `--personal-terminal --single-terminal-reply-fallback`. `--ambient-target` is optional; ambient streams
        /// follow whichever allowed session is currently selected.
        var ambient: AmbientOptions?
        /// `--device-diagnostics` (#234), only with `--personal-terminal`: where accepted diagnostics are
        /// stored. Without the flag the capability is not advertised and nothing is written.
        var diagnostics: URL?
        /// `--session-updates` (#609), only with `--personal-terminal`: sessions may send unsolicited updates
        /// through `haild notify`. Off by default.
        var sessionUpdates = false
        var sessionUpdatePolicy = SessionUpdatePolicy()
        /// Task deadlines require the separately enabled connected-update path. Both remain off by default.
        var taskProgress = false
        var sessionUpdateSpeechRoot: URL?
        /// `--host-health` (#614), only with `--personal-terminal`: answer a device's `health` with the doctor
        /// summary. Without the flag `host_health` is not advertised and the request is refused.
        var health = false
        /// `--voice-routes` (#636), only with `--personal-terminal`: the owner's named routes file, an absolute path.
        /// A file that is missing or does not load refuses startup, so a request naming a session never goes
        /// elsewhere because the routes were silently off.
        var voiceRoutes: URL?
    }

    // Each accepted flag is an explicit branch; combinations are validated after parsing.
    // swiftlint:disable:next cyclomatic_complexity
    static func options(_ arguments: [String]) throws -> Options {
        var address: String?, port: UInt16?
        var authorizer: (any HostSessionAuthorizing)?, personalTerminal = false
        // Value-free switches: `--single-terminal-reply-fallback`, `--device-diagnostics` (#234), and the rest below.
        var switches: Set<String> = [], replySocket: URL?, ambient: [String: String] = [:], voiceRoutes: URL?
        var speechRoot: URL?, updateLimits: [String: String] = [:]
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            switch flag {
            case "--bind": address = rest.popFirst()
            case "--port":
                if let value = rest.popFirst(), let parsed = UInt16(value), parsed > 0 { port = parsed }
            case "--connection-probe":
                guard authorizer == nil else { throw WebSocketListenerError.invalidArguments }
                authorizer = ConnectionProbeAuthorizer()
            case "--personal-terminal":
                guard authorizer == nil else { throw WebSocketListenerError.invalidArguments }
                authorizer = PersonalTerminalAuthorizer()
                personalTerminal = true
            case "--reply-socket": replySocket = try path(from: &rest)
            case "--voice-routes" where voiceRoutes == nil: voiceRoutes = try path(from: &rest, absolute: true)
            case "--session-update-speech-root" where speechRoot == nil:
                speechRoot = try path(from: &rest, absolute: true)
            case "--session-update-per-session-limit", "--session-update-window-seconds":
                try parseSessionUpdateLimit(flag, from: &rest, into: &updateLimits)
            case "--single-terminal-reply-fallback", "--device-diagnostics",
                 "--ambient-reply-control", "--session-updates", "--task-progress", "--host-health":
                switches.insert(flag)
            case "--ambient-rightyo", "--ambient-rightyo-config", "--ambient-target", "--ambient-ack-clips",
                 "--ambient-destinations", "--ambient-duck-timeout":
                try parseAmbient(flag, from: &rest, into: &ambient)
            default: throw WebSocketListenerError.invalidArguments
            }
        }
        guard let address, let port, let authorizer else { throw WebSocketListenerError.invalidArguments }
        return try finishOptions(Options(address: address, port: port, authorizer: authorizer),
            personalTerminal: personalTerminal, switches: switches,
            paths: ExtraPaths(reply: replySocket, voice: voiceRoutes, speech: speechRoot, limits: updateLimits),
            ambient: ambient)
    }

    private struct ExtraPaths {
        var reply: URL?, voice: URL?, speech: URL?
        var limits: [String: String] = [:]
    }

    private static func finishOptions(
        _ seed: Options, personalTerminal: Bool, switches: Set<String>,
        paths: ExtraPaths, ambient: [String: String]
    ) throws -> Options {
        guard personalTerminal || (paths.reply == nil && switches.isEmpty && paths.voice == nil && paths.speech == nil),
              !switches.contains("--task-progress") || switches.contains("--session-updates"),
              paths.speech == nil || switches.contains("--session-updates"),
              ambient.isEmpty || (personalTerminal && switches.contains("--single-terminal-reply-fallback")) else {
            throw WebSocketListenerError.invalidArguments
        }
        var options = seed
        options.personalTerminal = personalTerminal ? (paths.reply ?? LocalReplyEndpoint.standardSocket()) : nil
        options.singleTerminalReplyFallback = switches.contains("--single-terminal-reply-fallback")
        options.ambient = try ambientOptions(ambient, switches)
        options.diagnostics = switches.contains("--device-diagnostics") ? DiagnosticLog.standardDirectory() : nil
        options.sessionUpdates = switches.contains("--session-updates")
        options.sessionUpdatePolicy = try sessionUpdatePolicy(paths.limits, enabled: options.sessionUpdates)
        options.taskProgress = switches.contains("--task-progress")
        options.sessionUpdateSpeechRoot = paths.speech
        options.health = switches.contains("--host-health")
        options.voiceRoutes = paths.voice
        return options
    }
}

extension ConnectionProbeDaemon {
    /// The listener and reply endpoint for `options`, sharing `audit` between the `--reply-to` socket and
    /// ambient dispatches (#203).
    static func compose(
        _ options: Options, host: HailHost, hostName: String, audit: AuditLog,
        timing: RightyoChildProcess.Timing = .init(), log: @escaping @Sendable (WebSocketListenerEvent) -> Void
    ) async throws -> (WebSocketListener, LocalReplyEndpoint?) {
        var authorizer = options.authorizer
        var ambient: (any AmbientListenerWiring)?
        #if os(macOS)
        if let ambientOptions = options.ambient {
            let router = try await ambientRouter(ambientOptions, host: host, timing: timing, audit: audit, log: log)
            authorizer = PersonalTerminalAuthorizer(ambientAudio: AmbientAudioGate(target: nil, sink: router))
            ambient = router
        }
        #endif
        if let directory = options.diagnostics {
            let diagnostics = DiagnosticLog(directory: directory)
            await ambient?.observe(diagnostics) // The phone's playback reports, for reply control (rightyo#124).
            authorizer = PersonalTerminalAuthorizer(ambientAudio: authorizer.ambientAudio, diagnostics: diagnostics)
        }
        // Personal terminal only, checked again here as well as in `options` (#614 review).
        if options.health, options.personalTerminal != nil {
            authorizer = PersonalTerminalAuthorizer(ambientAudio: authorizer.ambientAudio,
                                                    diagnostics: authorizer.diagnostics,
                                                    health: HostHealthService().current)
        }
        #if os(macOS)
        if let file = options.voiceRoutes {
            // Options allow routes only with the personal terminal; anything else is a wiring fault, never "off".
            guard let personal = authorizer as? PersonalTerminalAuthorizer else {
                throw WebSocketListenerError.invalidArguments
            }
            authorizer = personal.naming(try voiceRoutes(file, log: log))
        }
        #endif
        let listener = try WebSocketListener(
            bindAddress: options.address, port: options.port, host: host,
            authorizer: authorizer, hostName: hostName,
            singleTerminalReplyFallback: options.singleTerminalReplyFallback, ambient: ambient, log: log
        )
        try await configureProactive(listener, options: options)
        let replyEndpoint = try options.personalTerminal.map { socket in
            try LocalReplyEndpoint(socketURL: socket, destination: listener, audit: audit)
        }
        return (listener, replyEndpoint)
    }

    static func configureProactive(_ listener: WebSocketListener, options: Options) async throws {
        guard options.personalTerminal != nil else {
            guard !options.sessionUpdates, !options.taskProgress, options.sessionUpdateSpeechRoot == nil else {
                throw WebSocketListenerError.invalidArguments
            }
            return
        }
        if options.sessionUpdates { await listener.configureSessionUpdatePolicy(options.sessionUpdatePolicy) }
        #if os(macOS)
        if let root = options.sessionUpdateSpeechRoot {
            await listener.configureSessionUpdateSpeech(try OwnedSessionUpdateSpeechRenderer(outputRoot: root))
        }
        #endif
        if options.taskProgress { await listener.enableTaskProgress() }
    }

    struct AmbientOptions: Equatable {
        var executable: URL, config: URL, target: String?
        var ackClips: URL? // `--ambient-ack-clips` (rightyo#105); nil or no clips leaves acknowledgements off.
        var replyControl = false // `--ambient-reply-control` (rightyo#124), only with `--device-diagnostics`.
        var destinations: URL? // `--ambient-destinations` (#552); a missing file leaves spoken notes off.
        /// `--ambient-duck-timeout` (#735): seconds in `AmbientRightyoRouter.duckTimeoutRange`; nil uses the default.
        var duckTimeout: TimeInterval?
        /// Where spoken notes keep their Shortcut inputs (#552); tests point it at a scratch folder.
        var noteInputs = VoiceNoteInputs()
        // Only the running daemon reads the host settings and opts in to live HAL observation.
        var dictationBundleIDs: Set<String>?
    }

    /// A flag's path: never empty and, when `absolute`, starting at `/`.
    fileprivate static func path(from rest: inout ArraySlice<String>, absolute: Bool = false) throws -> URL {
        guard let path = rest.popFirst(), !path.isEmpty, !absolute || path.hasPrefix("/") else {
            throw WebSocketListenerError.invalidArguments
        }
        return URL(fileURLWithPath: path)
    }

    /// Each ambient flag once, with a value: paths absolute, the target never another option, the duck timeout digits.
    fileprivate static func parseAmbient(
        _ flag: String, from rest: inout ArraySlice<String>, into ambient: inout [String: String]
    ) throws {
        let digits = { (value: String) in value.count <= 6 && value.allSatisfy { ("0"..."9").contains($0) } }
        guard ambient[flag] == nil, let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("-"),
              flag == "--ambient-duck-timeout" ? digits(value) : flag == "--ambient-target" || value.hasPrefix("/")
        else {
            throw WebSocketListenerError.invalidArguments
        }
        ambient[flag] = value
    }

    fileprivate static func ambientOptions(_ ambient: [String: String], _ on: Set<String>) throws -> AmbientOptions? {
        let control = on.contains("--ambient-reply-control"), diagnostics = on.contains("--device-diagnostics")
        guard !control || (!ambient.isEmpty && diagnostics) else { throw WebSocketListenerError.invalidArguments }
        guard !ambient.isEmpty else { return nil }
        guard let executable = ambient["--ambient-rightyo"], let config = ambient["--ambient-rightyo-config"] else {
            throw WebSocketListenerError.invalidArguments
        }
        let duckTimeout = try ambient["--ambient-duck-timeout"].map { value in
            guard let seconds = TimeInterval(value), AmbientRightyoRouter.duckTimeoutRange.contains(seconds) else {
                throw WebSocketListenerError.invalidArguments
            }
            return seconds
        }
        return AmbientOptions(executable: URL(fileURLWithPath: executable), config: URL(fileURLWithPath: config),
                              target: ambient["--ambient-target"],
                              ackClips: ambient["--ambient-ack-clips"].map(URL.init(fileURLWithPath:)),
                              replyControl: control,
                              destinations: ambient["--ambient-destinations"].map(URL.init(fileURLWithPath:)),
                              duckTimeout: duckTimeout)
    }

    #if os(macOS)
    /// The owner's voice routes (#636), logged by count only. Asked for but missing, or failing to load, they refuse
    /// startup rather than letting a named request go to whichever target was chosen before.
    static func voiceRoutes(
        _ file: URL, log: @Sendable (WebSocketListenerEvent) -> Void
    ) throws -> VoiceRoutes {
        do {
            guard let routes = try VoiceRoutes.load(file) else { throw VoiceRoutes.LoadError.missing }
            log(.init(event: "voice_routes", detail: "count=\(routes.routes.count)"))
            return routes
        } catch let error as VoiceRoutes.LoadError {
            log(.init(event: "voice_routes", detail: "error=\(error)"))
            throw VoiceRoutesStartupError(path: file.path, reason: error)
        }
    }

    /// A routes file that stopped startup, named so the operator can find it: `--voice-routes <path>: missing`.
    public struct VoiceRoutesStartupError: Error, Equatable, CustomStringConvertible {
        public let path: String
        public let reason: VoiceRoutes.LoadError
        public var description: String { "--voice-routes \(path): \(reason)" }
    }

    /// Startup validation (#203, #327): the executable and config pass the child's own checks; when an optional
    /// `--ambient-target` is supplied it is also validated as listed, alive and bound. Fresh ambient streams always
    /// resolve their own binding against the owner's current policy generation before admission.
    static func ambientRouter(
        _ options: AmbientOptions, host: HailHost, timing: RightyoChildProcess.Timing = .init(),
        audit: AuditLog? = nil, log: @escaping @Sendable (WebSocketListenerEvent) -> Void
    ) async throws -> AmbientRightyoRouter {
        try RightyoChildProcess.validate(executable: options.executable, config: options.config)
        var binding = ""
        if let target = options.target {
            // The reply block quotes the target: an unsafe or guarded id would refuse every stream, so refuse now.
            try RightyoInputConsumer.validateTarget(target)
            let listing = try await host.registry.listing()
            guard let listed = listing.first(where: { $0.info.id == target }) else {
                throw HostError.unknownTarget(target)
            }
            guard listed.info.alive, let listedBinding = listed.binding, !listedBinding.isEmpty else {
                throw RightyoInputError.unavailableBinding
            }
            binding = listedBinding
        }
        let library = options.ackClips.map(AmbientAckLibrary.init(directory:))
        let clips = library.flatMap { $0.isEmpty ? nil : $0 }
        // Skipped clips are counted even when none loaded, so a too-large recording is never silent.
        if let library { log(.init(event: "ambient_ack_clips", detail: library.startupDetail)) }
        var configuration = AmbientRightyoRouter.Configuration(
            executable: options.executable, config: options.config, target: options.target, binding: binding,
            timing: timing, audit: audit, acknowledgements: clips, replyControl: options.replyControl
        )
        if let bundles = options.dictationBundleIDs {
            configuration.dictation = await DictationInputMonitor.live(bundles)
        }
        if let duckTimeout = options.duckTimeout { configuration.duckTimeout = duckTimeout }
        // Spoken notes (#552): a malformed file leaves them off and says so, rather than refusing to start.
        if let file = options.destinations {
            // Inputs a haild left mid-Shortcut, in its own folder and off the startup path: never a wait for ready.
            VoiceNoteInputs.inBackground { [inputs = options.noteInputs] in inputs.sweep() }
            do {
                configuration.destinations = try VoiceDestinations.load(file)
                let count = configuration.destinations.map { "count=\($0.destinations.count)" } ?? "missing"
                log(.init(event: "ambient_destinations", detail: count))
            } catch {
                log(.init(event: "ambient_destinations", detail: "error=\(error)"))
            }
        }
        return AmbientRightyoRouter(configuration: configuration, log: log)
    }
    #endif
}

/// Startup-only cap validation, shared by the parsed options and proactive listener composition (#1258).
extension ConnectionProbeDaemon {
    struct SessionUpdateLimitError: Error, CustomStringConvertible {
        var description: String {
            "sessionUpdatePerSessionLimit (1...10000) and sessionUpdateWindowSeconds (1...86400) "
                + "must both be positive integers and require sessionUpdates: true"
        }
    }

    private static func parseSessionUpdateLimit(
        _ flag: String, from rest: inout ArraySlice<String>, into limits: inout [String: String]
    ) throws {
        guard limits[flag] == nil, let value = rest.popFirst() else { throw SessionUpdateLimitError() }
        limits[flag] = value
    }

    private static func sessionUpdatePolicy(_ values: [String: String], enabled: Bool) throws -> SessionUpdatePolicy {
        guard !values.isEmpty else { return SessionUpdatePolicy(enabled: enabled) }
        func integer(_ key: String, maximum: Int) throws -> Int {
            guard let raw = values[key], !raw.isEmpty, raw.count <= 5,
                  raw.allSatisfy({ ("0"..."9").contains($0) }),
                  let value = Int(raw), (1...maximum).contains(value) else { throw SessionUpdateLimitError() }
            return value
        }
        guard enabled else { throw SessionUpdateLimitError() }
        let limit = try integer("--session-update-per-session-limit", maximum: 10_000)
        let seconds = try integer("--session-update-window-seconds", maximum: 86_400)
        return SessionUpdatePolicy(enabled: enabled, perSessionLimit: limit, window: .seconds(seconds))
    }
}

extension WebSocketListener {
    func configureSessionUpdatePolicy(_ policy: SessionUpdatePolicy) { sessionUpdates.policy = policy }
}
