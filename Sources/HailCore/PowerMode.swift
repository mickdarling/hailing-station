public import Foundation

/// The station's power modes. Duck is the host's name for Privacy, and capture routes are implementation details.
public enum PowerMode: String, Codable, CaseIterable, Sendable {
    case ambientOn, ambientOff, privacy, media

    /// Uses the existing switch state and the selected stream's host notices. Confirmed Privacy takes precedence,
    /// including when the host has stopped listening; media mode applies only while Ambient is on here.
    public static func resolve(
        listening: StationMenuStatus.Listening, privacy: PrivacySwitchStatus? = nil,
        media: MediaModeStatus? = nil, now: Date = .now
    ) -> Self {
        if privacy?.isPrivate == true { return .privacy }
        guard listening.isOn else { return .ambientOff }
        if let media, media.on, media.expires.map({ $0 > now }) ?? true { return .media }
        return .ambientOn
    }
}
