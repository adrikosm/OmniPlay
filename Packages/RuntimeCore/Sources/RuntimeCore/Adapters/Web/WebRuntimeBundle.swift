import Foundation
import Synchronization

/// The injected scripts, loaded from the package resources and specialised with the game's profile and saves.
public enum WebRuntimeBundle {
    public static let version = 22
    public static let isolatedScripts = ["omniplay-bootstrap", "omniplay-console", "omniplay-heartbeat"]
    /// Order matters: storage runs first so localStorage is seeded before any game script reads it.
    public static let pageScripts = [
        "omniplay-page-console", "omniplay-storage", "omniplay-nw-shim", "omniplay-audio", "omniplay-compat", "omniplay-input",
        "omniplay-pause", "omniplay-state", "omniplay-translate", "omniplay-web-state",
    ]

    /// Only injects scripts relevant to `profile`, avoiding dead JS parsing and unused polling timers.
    public static func pageScripts(for profile: WebProfile) -> [String] {
        var scripts = ["omniplay-page-console", "omniplay-storage"]
        if profile.nwUndefined || !profile.shims.isEmpty {
            scripts.append("omniplay-nw-shim")
        }
        scripts.append(contentsOf: ["omniplay-audio", "omniplay-compat", "omniplay-input", "omniplay-pause"])
        if profile.rpgMaker {
            scripts.append("omniplay-state")
        } else if !profile.flash && !profile.kirikiri {
            scripts.append("omniplay-web-state")
        }
        if profile.translation || profile.liveTranslation {
            scripts.append("omniplay-translate")
        }
        return scripts
    }

    private static let templates = Mutex<[String: String]>([:])

    private static func template(_ name: String) throws -> String {
        if let cached = templates.withLock({ $0[name] }) {
            return cached
        }
        guard let url = Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "WebRuntimeAssets") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(name).js"])
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        templates.withLock { $0[name] = text }
        return text
    }

    public static func source(_ name: String, profile: WebProfile, saves: String = "{}") throws -> String {
        var source = try template(name)
            .replacingOccurrences(of: "__OMNIPLAY_PROFILE__", with: profile.json)
        if source.contains("__OMNIPLAY_SAVES__") {
            // A JSON object literal treats __proto__ specially; JSON.parse preserves every game's exact storage key.
            let encoded = try JSONEncoder().encode(saves)
            guard let literal = String(data: encoded, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            source = source.replacingOccurrences(of: "__OMNIPLAY_SAVES__", with: "JSON.parse(\(literal))")
        }
        return source
    }
}
