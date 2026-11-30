import Foundation

/// AVAudioSession is process-wide. Keep weak claims so a retired window cannot hold it indefinitely.
@MainActor
final class AudioSessionOwners {
    static let shared = AudioSessionOwners()
    private let owners = NSHashTable<AnyObject>.weakObjects()

    func claim(_ owner: AnyObject) { owners.add(owner) }
    func release(_ owner: AnyObject) { owners.remove(owner) }
    var isUnowned: Bool { owners.allObjects.isEmpty }
}
