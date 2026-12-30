public import Foundation

/// A tap on the privacy switch (#735 S-6) still waiting for the host's `duck_mode` notice: the state asked for and when.
public struct PrivacyRequest: Equatable, Sendable {
    public let on: Bool
    public let at: Date

    public init(on: Bool, at: Date = Date()) {
        (self.on, self.at) = (on, at)
    }
}

/// The device's own part of the privacy switch for one host (#735 S-6): a tap waiting for the host's notice, and
/// whether the host ended this connection's ambient stream after confirming privacy on.
public struct PrivacySwitchLocal: Equatable, Sendable {
    public var request: PrivacyRequest?
    public var listeningStopped = false
    /// The last explicit Off left another device holding the next start. Cleared with the live notice or socket.
    var heldElsewhere = false

    public init(request: PrivacyRequest? = nil, listeningStopped: Bool = false) {
        (self.request, self.listeningStopped) = (request, listeningStopped)
    }
}

/// What the station's privacy switch shows (#735 S-6, privacy is internally duck). Mick's rule: it shows PRIVATE
/// only while the host has positively confirmed privacy on a live connection. Every state that is not confirmed
/// (no notice yet, a connection that is not ready, a stale or lapsed notice, a tap still waiting for its notice) shows
/// NOT private, as "Recording may be on". The switch follows the host's notice, never the local tap.
public struct PrivacySwitchStatus: Equatable, Sendable {
    /// How long a tap waits for the host's notice before the switch stops waiting. It then shows the host's last
    /// confirmed state, or "Recording may be on" when there is none.
    public static let pendingTimeout: TimeInterval = 10

    public enum Shown: Equatable, Sendable {
        /// The host confirmed privacy on, on this live connection.
        case confirmedPrivate
        /// Privacy is confirmed on this connection, but the host or local capture stopped listening.
        /// The switch stays usable to turn privacy off without starting the microphone.
        case privateListeningUnavailable
        /// The host confirmed privacy off, on this live connection.
        case confirmedNotPrivate
        /// Anything else: unknown, connecting, stale, lapsed, or a tap waiting for its notice.
        case unconfirmed
    }

    public let shown: Shown
    /// A tap is waiting for the host's notice.
    public let pending: Bool
    /// Another holder is a reason to retry Off, never confirmation of this stream's privacy.
    public let heldElsewhere: Bool

    /// Direction for the next explicit tap once the control is enabled.
    public var nextRequestOn: Bool { !isPrivate && !heldElsewhere }

    /// The only states in which the switch and indicator say private: both confirmed by the host.
    public var isPrivate: Bool { shown == .confirmedPrivate || shown == .privateListeningUnavailable }

    /// `ready`: the host's connection is ready now. `duck`: the host's last `duck_mode` on this connection, if any.
    /// `requested`: a tap still waiting for its notice, if any. `listeningStopped`: the stream ended on this
    /// connection and this device is no longer listening.
    public init(ready: Bool, duck: DuckModeStatus?, requested: PrivacyRequest?, listeningStopped: Bool = false,
                heldElsewhere: Bool = false, now: Date = Date()) {
        pending = ready && requested.map { now < $0.at.addingTimeInterval(Self.pendingTimeout) } == true
        self.heldElsewhere = ready && heldElsewhere && requested?.on != true
        guard ready, !pending, let duck else {
            shown = .unconfirmed
            return
        }
        // An on notice past its expiry is no longer a confirmation.
        guard duck.isOn(now: now) else {
            shown = .confirmedNotPrivate
            return
        }
        shown = listeningStopped ? .privateListeningUnavailable : .confirmedPrivate
    }

    public var title: String {
        switch shown {
        case .confirmedPrivate: "Private"
        case .privateListeningUnavailable: "Privacy on \u{00B7} listening unavailable"
        case .confirmedNotPrivate: "Not private"
        case .unconfirmed: "Recording may be on"
        }
    }

    public var detail: String {
        if pending { return "Waiting for the Mac to confirm." }
        if heldElsewhere {
            return "Privacy was on for another device. Turn it off there, then retry Off here."
        }
        switch shown {
        case .confirmedPrivate: return "The Mac confirmed privacy. It is only listening for its name."
        case .privateListeningUnavailable:
            return "The Mac confirmed privacy. Ambient listening has stopped on this device. "
                + "Turn privacy off, then start listening when you’re ready."
        case .confirmedNotPrivate: return "The Mac is recording and sending requests."
        case .unconfirmed: return "The Mac has not confirmed privacy."
        }
    }
}
