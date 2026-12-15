import Foundation
import OverlayVFS

/// Adobe Flash (.swf) games in the web runtime, through Ruffle WebAssembly. The engine's host page and
/// WebAssembly come from the app bundle (`RuffleWeb/`, built by `Scripts/native/build-ruffle.sh`) as an extra
/// layer under `/__omniplay_ruffle/` so it never collides with a game's own files.
public enum RuffleWeb {
    public static let bundleFolder = "RuffleWeb"
    public static let assetPrefix = "__omniplay_ruffle"
    public static let layerName = "engine/ruffle"

    /// The engine's files in the app bundle, when this build carries them.
    public static func engineRoot(bundle: Bundle = .main) -> URL? {
        guard let url = bundle.resourceURL?.appending(path: bundleFolder, directoryHint: .isDirectory) else { return nil }
        let prefix = url.appending(path: assetPrefix, directoryHint: .isDirectory)
        let fm = FileManager.default
        guard fm.fileExists(atPath: prefix.appending(path: "index.html").path(percentEncoded: false)),
              fm.fileExists(atPath: prefix.appending(path: "ruffle.js").path(percentEncoded: false)) else { return nil }
        return url
    }

    /// Above the game's own layers so `/__omniplay_ruffle/*` always resolves to the bundled engine.
    static func layer(root: URL) -> OverlayLayer {
        OverlayLayer(tier: .overrides, root: root, name: layerName, priority: 1500)
    }

    /// The host page to open, passing the target SWF's logical path in the query string.
    static func entry(swf: String?) -> String {
        guard let swf, !swf.isEmpty else { return "\(assetPrefix)/index.html" }
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&=#"))
        let encoded = swf.addingPercentEncoding(withAllowedCharacters: allowed) ?? swf
        return "\(assetPrefix)/index.html?swf=\(encoded)"
    }
}
