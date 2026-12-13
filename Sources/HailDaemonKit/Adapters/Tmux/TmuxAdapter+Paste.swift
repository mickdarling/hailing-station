// Pane observation and the buffered paste stay together with submission admission.
// swiftlint:disable file_length
import Foundation
import Synchronization

/// One look at a pane (#304), from one tmux invocation. Decisions read only the text ending at the cursor, where a
/// line editor keeps unsubmitted input; text elsewhere (a transcript echoing an earlier prompt) is not evidence.
struct PaneObservation: Equatable, Sendable {
    static let cursorFormat = "#{cursor_x},#{cursor_y},#{pane_width}"
    var rows: [String]
    var cursorX: Int
    var cursorY: Int
    /// The pane's width in columns, when tmux reported it.
    var width: Int?

    var isBlank: Bool { rows.allSatisfy { $0.allSatisfy(\.isWhitespace) } }

    /// What the input at the cursor shows relative to a delivered text.
    enum Input: Equatable {
        /// The tail (or a paste placeholder) ends at a cursor past column 0 (also after an Enter taken as a newline).
        case holding
        /// The tail ends right before a cursor in column 0: a terminal ended the line, or the text filled its row.
        case lineEnded
        /// Neither the tail nor a placeholder ends at the cursor, under any reading of the cursor row.
        case clear

        var isDrawn: Bool { self == .holding || self == .lineEnded }
    }

    /// Whether text is pending at the cursor (#304): held there, or ended by a column-0 cursor right after a row
    /// that is full width (the text wrapped or exactly filled it). A shorter row before a column-0 cursor is a
    /// completed line, as a shell or `cat` leaves after taking an Enter.
    func pending(_ tail: PayloadTail?) -> Bool {
        let input = input(tail)
        guard input == .lineEnded, let width, cursorY > 0 else { return input == .holding }
        return [1, 2].contains { unknown in
            rows[cursorY - 1].reduce(0) { $0 + ($1.unicodeScalars.first.flatMap(Self.columnWidth) ?? unknown) } >= width
        }
    }

    /// `tail` nil checks only for a paste placeholder. A character of unknown column width on the cursor row (an
    /// arrow or emoji in a shell prompt, say) is read both as one column and as two: the text counts as drawn when
    /// it ends at the cursor under either reading, so a miscount can never hide pending text, and as clear only
    /// when it ends there under neither.
    func input(_ tail: PayloadTail?) -> Input {
        let count = max(tail?.scalars.count ?? 0, Self.placeholderReach)
        let drawn = [1, 2].contains { unknownWidth in
            let before = scalarsBeforeCursor(atLeast: count, unknownWidth: unknownWidth)
            return (tail.map { before.ends(with: $0.scalars) } ?? false) || Self.endsInPastePlaceholder(before)
        }
        guard drawn else { return .clear }
        return cursorX > 0 ? .holding : .lineEnded
    }

    /// The non-whitespace scalars that end at the cursor: the cursor row up to the cursor column, preceded by as
    /// many earlier rows as it takes to hold `count` scalars (wrapping and indentation never interrupt a match).
    /// A character of unknown width on the cursor row counts as `unknownWidth` columns.
    func scalarsBeforeCursor(atLeast count: Int, unknownWidth: Int) -> [Unicode.Scalar] {
        guard cursorY < rows.count else { return [] }
        var collected = Self.visible(Self.prefix(of: rows[cursorY], columns: cursorX, unknownWidth: unknownWidth))
        var row = cursorY
        while collected.count < count, row > 0 {
            row -= 1
            collected = Self.visible(rows[row][...]) + collected
        }
        return collected
    }

    private static func visible(_ text: Substring) -> [Unicode.Scalar] {
        text.unicodeScalars.filter { !$0.properties.isWhitespace }
    }

    /// The part of `row` drawn left of `columns`, counting wide scalars as two columns, combining ones as none, and
    /// a character whose width is not known for certain as `unknownWidth`.
    static func prefix(of row: String, columns: Int, unknownWidth: Int = 1) -> Substring {
        var used = 0
        var end = row.startIndex
        for character in row {
            let width = character.unicodeScalars.first.flatMap(columnWidth) ?? unknownWidth
            guard used + width <= columns else { break }
            used += width
            end = row.index(after: end)
        }
        return row[..<end]
    }

    /// Column width where it is known for certain (East Asian Width narrow or wide in every terminal), else nil.
    private static func columnWidth(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar.value {
        case 0x20...0x7E, 0xA0...0x2FF, 0x370...0x52F, 0x2010...0x205E, 0x2190...0x21FF, 0x2500...0x259F,
             0x2768...0x2775: return 1
        case 0x0300...0x036F, 0x200B...0x200F, 0xFE00...0xFE0F: return 0
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD: return 2
        default: return nil
        }
    }

    // MARK: Claude Code heuristic

    /// How far back a placeholder is looked for.
    static let placeholderReach = 48
    /// Claude Code collapses a long paste into `[Pasted text #N]` or `[Pasted text #N +M lines]` in its input, so
    /// the payload's own tail is never drawn. This is the one target-specific rule in the submit path: a cursor
    /// that ends in such a placeholder (whitespace removed) is treated as holding pasted text. It cannot fire in
    /// a shell or other line editor unless that text is literally typed there, and then holding is the truth.
    static func endsInPastePlaceholder(_ scalars: [Unicode.Scalar]) -> Bool {
        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars.suffix(placeholderReach))
        return String(text).contains(#/\[Pastedtext#\d+(\+\d+lines?)?\]$/#)
    }
}

/// The end of a delivered text as a terminal shows it: its last non-whitespace scalars (#304).
struct PayloadTail: Equatable, Sendable {
    static let length = 32
    let scalars: [Unicode.Scalar]

    init(_ text: String) {
        scalars = Array(text.unicodeScalars.filter { !$0.properties.isWhitespace }.suffix(Self.length))
    }
}

extension PaneObservation {
    /// Parses the capture followed by the `x,y[,width]` line; nil when the output does not end in one.
    init?(captured stdout: String) {
        var lines = stdout.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let parts = (lines.popLast() ?? "").split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
        guard (2...3).contains(parts.count), let x = parts[0], let y = parts[1], x >= 0, y >= 0 else { return nil }
        while lines.count <= y { lines.append("") }
        self.init(rows: lines, cursorX: x, cursorY: y, width: parts.count == 3 ? parts[2] : nil)
    }
}

private extension Array where Element == Unicode.Scalar {
    func ends(with suffix: [Unicode.Scalar]) -> Bool {
        !suffix.isEmpty && count >= suffix.count && Array(self[(count - suffix.count)...]) == suffix
    }
}

extension TmuxAdapter {
    /// Puts `text` into a uniquely named tmux buffer (`set-buffer`, then `set-buffer -a` per chunk, so no single
    /// argv grows with the text and nothing reaches the pane yet) and pastes it in one piece with `-p`: bracketed
    /// when the target asked for it. `-d` deletes the buffer once pasted, and a failure, refusal or abandonment
    /// before then deletes it. Actor evidence updates after launch completion; returns the preceding look.
    func paste(
        _ text: String, into session: Session, control: TmuxDeliveryControl, pasting: () -> Void
    ) async throws -> PaneObservation? {
        try control.requirePasteAuthority()
        let pending = [PayloadTail(text), lastTails[session.paneID]]
        let buffer = "hail-\(UUID().uuidString)"
        do {
            for (index, chunk) in Self.chunks(text, size: chunkSize).enumerated() {
                let append = index == 0 ? [] : ["-a"]
                let fill = ["set-buffer"] + append + ["-b", buffer, "--", Self.bufferArgument(chunk)]
                try control.check()
                try await tmux(fill, failure: AdapterError.deliveryFailed)
            }
            // Right before the paste: the identity (threat model B3), then the input (text that appeared at the cursor
            // while the buffer filled), then abandonment, so a cancellation during either lookup stops the paste.
            _ = try await verified(control.target, binding: session.binding)
            let fresh = await observePane(session.paneID)
            if let fresh, await pendingIndex(fresh, pending, in: session.paneID) != nil {
                evidence.inputPending(.appeared, in: session.paneID, seen: fresh, own: pending[1])
                throw AdapterError.inputPending(reason: .appeared)
            }
            try control.check()
            try await pasteBuffer(
                buffer, holding: text, into: session, control: control, pasting: pasting
            )
            return fresh
        } catch {
            _ = try? await runner.run(tmuxPath, Self.baseArguments(socket: socket) + ["delete-buffer", "-b", buffer])
            throw error
        }
    }

    /// One look at the pane: rows, cursor and width from a single tmux invocation; nil when it cannot be read.
    nonisolated func observePane(_ paneID: String) async -> PaneObservation? {
        let look = ["capture-pane", "-p", "-t", paneID, ";", "display-message", "-p", "-t", paneID,
                    PaneObservation.cursorFormat]
        guard let result = try? await runner.run(tmuxPath, Self.baseArguments(socket: socket) + look),
              result.exitCode == 0 else { return nil }
        return PaneObservation(captured: result.stdout)
    }
}

/// One delivery's submit decision: caller cancellation and paste admission share one lock.
final class DeliveryAbandonment: Sendable {
    private enum State { case pending, abandoned, committed }
    private let state = Mutex(State.pending)
    /// Abandons a delivery that has not committed; a committed one is unaffected.
    func abandon() { state.withLock { if $0 == .pending { $0 = .abandoned } } }
    func check() throws { if state.withLock({ $0 == .abandoned }) { throw CancellationError() } }
    /// Commitment and paste launch share the same cancellation decision.
    func perform(_ operation: () throws -> Void) throws {
        try state.withLock {
            guard $0 == .pending else { throw CancellationError() }
            $0 = .committed
            try operation()
        }
    }
}

/// A fixed command pair and a bounded completion budget for one delivery and one buffer.
final class TmuxSubmissionTicket: Sendable {
    // A login shell can be reported with a leading dash. Commas delimit tmux format arguments.
    static let isRawShellFormat = "#{m/ri:^([-]?(" + TmuxPasteAgents.shells.joined(separator: "|")
        + ")([.]exe)?)?$,#{pane_current_command}}"
    static let shellRefusalMarker = "hail-framed-shell-refused"

    let delivery: UUID
    let executable: String
    let base: [String]
    let pane: String
    let binding: String
    let buffer: String
    let payload: String
    let paste: [String]
    let enter: [String]
    let classification: DeliveryClassification
    private let wrapper: TmuxPasteWrapper?
    private struct State { var admitted = false; var enters = 0 }
    private let state = Mutex(State())

    init(
        control: TmuxDeliveryControl, executable: String, base: [String], session: TmuxAdapter.Session,
        buffer: String, payload: String
    ) {
        delivery = control.id
        self.executable = executable
        self.base = base
        pane = session.paneID
        binding = session.binding
        self.buffer = buffer
        self.payload = payload
        classification = control.classification
        wrapper = classification == .framedPaste ? TmuxPasteWrapper(panePID: session.panePID) : nil
        if classification == .framedPaste {
            let refused = "display-message -p \(Self.shellRefusalMarker)"
            let probe = ["if-shell", "-F", "-t", pane, Self.isRawShellFormat, refused]
            let insert = "paste-buffer -p -d -b \(buffer) -t \(pane)"
            let submit = "send-keys -t \(pane) Enter"
            paste = wrapper?.guarded(insert, pane: pane, refusal: refused) ?? probe + [insert]
            enter = wrapper?.guarded(submit, pane: pane, refusal: refused) ?? probe + [submit]
        } else {
            paste = ["paste-buffer", "-p", "-d", "-b", buffer, "-t", pane]
            enter = ["send-keys", "-t", pane, "Enter"]
        }
    }

    func admit(_ operation: () throws -> Void) throws {
        try state.withLock {
            guard !$0.admitted else { throw DeliveryAdmissionError.invalidGate }
            try wrapper?.recheck()
            $0.admitted = true
            try operation()
        }
    }

    func complete(executable: String, base: [String], pane: String, operation: () throws -> Void) throws {
        try state.withLock {
            guard $0.admitted, $0.enters < 2, self.executable == executable,
                  self.base == base, self.pane == pane else { throw DeliveryAdmissionError.invalidGate }
            try wrapper?.recheck()
            $0.enters += 1
            try operation()
        }
    }
}

extension TmuxAdapter {
    /// Preparation never authorizes pane input. The fixed submission is admitted only at paste launch.
    func pasteBuffer(
        _ buffer: String, holding text: String, into session: Session,
        control: TmuxDeliveryControl, pasting: () -> Void
    ) async throws {
        guard buffer.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
              session.paneID.hasPrefix("%"), session.paneID.dropFirst().allSatisfy(\.isNumber) else {
            throw AdapterError.deliveryFailed("unexpected tmux buffer or pane name")
        }
        let ticket = TmuxSubmissionTicket(control: control, executable: tmuxPath,
                                           base: Self.baseArguments(socket: socket),
                                           session: session, buffer: buffer, payload: text)
        try control.prepare(ticket)
        let launch = CommandLaunch { operation in
            if let authority = control.authority {
                try authority.admit {
                    try control.abandoned.perform { try ticket.admit(operation) }
                }
            } else {
                try control.abandoned.perform { try ticket.admit(operation) }
            }
        }
        let result: CommandResult
        do {
            try await requireClearDialog(session)
            result = try await launchCommand(ticket.base + ticket.paste, control: control, launch: launch)
        } catch {
            if launch.evidence == .possiblyExecuted { pasting() }
            throw error
        }
        if ticket.classification == .framedPaste, result.stdout.contains(TmuxSubmissionTicket.shellRefusalMarker) {
            throw AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)
        }
        pasting()
        guard result.exitCode == 0 else { throw AdapterError.deliveryFailed(result.errorText) }
    }

    /// Completion consumes the admitted ticket; it never reacquires retired authority.
    func pressEnter(_ session: Session, control: TmuxDeliveryControl) async throws {
        let ticket = try control.submission()
        let launch = CommandLaunch { operation in
            try ticket.complete(executable: self.tmuxPath, base: Self.baseArguments(socket: self.socket),
                                pane: session.paneID, operation: operation)
        }
        let result: CommandResult
        do {
            try await requireClearDialog(session)
            result = try await launchCommand(ticket.base + ticket.enter, control: control, launch: launch)
        } catch {
            if launch.evidence == .possiblyExecuted { control.enterAttempted() }
            throw error
        }
        if ticket.classification == .framedPaste, result.stdout.contains(TmuxSubmissionTicket.shellRefusalMarker) {
            throw AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)
        }
        control.enterAttempted()
        guard result.exitCode == 0 else { throw AdapterError.deliveryFailed(result.errorText) }
    }

    private func launchCommand(
        _ arguments: [String], control: TmuxDeliveryControl, launch: CommandLaunch
    ) async throws -> CommandResult {
        if let runner = runner as? any GuardedCommandRunner {
            do {
                return try await runner.run(tmuxPath, arguments, launch: launch)
            } catch {
                // A gate may throw after launch. Preserve uncertain execution through handoff accounting;
                // held-refusal classification cannot establish that this command was unsent.
                guard launch.evidence == .possiblyExecuted else { throw error }
                throw AdapterError.deliveryFailed("command launch completion was not confirmed")
            }
        }
        guard control.authority == nil else { throw DeliveryAdmissionError.unsupported }
        // Unguarded synthetic runners retain their ordinary asynchronous command contract.
        try launch.perform {}
        return try await runner.run(tmuxPath, arguments)
    }
}

/// One caller's cancellation decision and immutable submission identity.
final class TmuxDeliveryControl: Sendable {
    let id = UUID()
    let target: String
    let authority: DeliveryAuthority?
    let classification: DeliveryClassification
    let abandoned = DeliveryAbandonment()
    private let ticket = Mutex<TmuxSubmissionTicket?>(nil)
    private let entered = Mutex(false)
    var didEnter: Bool { entered.withLock { $0 } }
    func enterAttempted() { entered.withLock { $0 = true } }

    init(target: String, authority: DeliveryAuthority) {
        self.target = target
        self.authority = authority
        classification = authority.classification
    }

    init(target: String, directClassification: DeliveryClassification) {
        self.target = target
        authority = nil
        classification = directClassification
    }

    func requirePasteAuthority() throws {
        guard classification != .framedPaste || authority?.supportsAdmission == true else {
            throw AdapterError.deliveryFailed(PastedContent.agentOnlyRefusal)
        }
    }

    func prepare(_ submission: TmuxSubmissionTicket) throws {
        try requirePasteAuthority()
        try ticket.withLock {
            guard $0 == nil, submission.delivery == id else { throw DeliveryAdmissionError.invalidGate }
            $0 = submission
        }
    }

    func submission() throws -> TmuxSubmissionTicket {
        try ticket.withLock {
            guard let ticket = $0 else { throw DeliveryAdmissionError.invalidGate }
            return ticket
        }
    }

    func check() throws {
        try authority?.requireCurrent()
        try abandoned.check()
    }
}
