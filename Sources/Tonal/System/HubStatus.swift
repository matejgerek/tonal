import Foundation

/// Tells Hub (github.com/matejgerek/hub) whether Tonal holds System Audio Recording, so Hub can
/// show it. macOS answers that question only to the app itself. Does nothing on a Mac without Hub.
@MainActor
enum HubStatus {
    private static let request = Notification.Name("com.matejgerek.hub.status.request")
    private static var observer: NSObjectProtocol?

    /// Reports now, and again each time Hub asks.
    static func start() {
        observer = DistributedNotificationCenter.default().addObserver(forName: request, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { report() }
        }
        report()
    }

    /// Writes ~/Library/Application Support/Hub/status/<bundle id>.json (schema hub-status/1).
    static func report() {
        let fm = FileManager.default
        guard let id = Bundle.main.bundleIdentifier,
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let folder = support.appendingPathComponent("Hub/status", isDirectory: true)
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else { return }

        var permissions: [String: String] = [:]
        switch AudioPermission.rawPreflight {
        case 0: permissions["audio-capture"] = "granted"
        case 1: permissions["audio-capture"] = "denied"
        case 2: permissions["audio-capture"] = "undetermined"
        default: break
        }
        let status: [String: Any] = [
            "schema": "hub-status/1",
            "id": id,
            "reported": ISO8601DateFormatter().string(from: Date()),
            "permissions": permissions,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: status) else { return }
        try? data.write(to: folder.appendingPathComponent("\(id).json"), options: .atomic)
    }
}
