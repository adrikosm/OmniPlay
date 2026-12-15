import Foundation
import GameCore

/// Ren'Py: `lib/` folder names are an exact Python-generation oracle; vc_version.py / __init__.py give the version.
public struct RenPyDetector: Detector {
    public let id = DetectorID.renpy
    public let version = 2
    public init() {}

    public func probe(_ ctx: ScanContext, facts: StructureFacts) throws -> DetectorReport {
        var r = DetectorReport()
        let hasRenpy = ctx.entry("renpy")?.isDir == true
        let firstScript = ctx.glob("game/*.rpyc", limit: 1).first
        let hasGame = ctx.entry("game")?.isDir == true
            && (firstScript != nil || !ctx.glob("game/*.rpa", limit: 1).isEmpty || !ctx.glob("game/*.rpy", limit: 1).isEmpty)
        guard hasRenpy || hasGame else { return r }
        r.claimFamily(.renpy, hasRenpy && hasGame ? 0.97 : 0.85)
        if hasRenpy {
            r.add(id, .present(path: "renpy"), 0.9, .directoryStructure, "renpy/ engine folder present")
        }
        if let s = firstScript, let h = ctx.header(s.realRel, bytes: 10), h.elementsEqual("RENPY RPC2".utf8) {
            r.add(id, .magic(path: s.realRel, bytes: "RENPY RPC2"), 0.95, .fileMagic, "\(s.realRel) is compiled Ren'Py script")
        }
        if !hasRenpy {
            r.partial.warnings.append(.note("renpy/ folder missing; detected from game/ scripts only"))
        }
        r.partial.title = Self.title(ctx)

        var version: EngineVersion?
        // Ren'Py writes `version = '8.5.3.26051504'` (7.8.x: `u'...'`); `vc_version = 1234` in older releases is not it.
        if let vc = ctx.text("renpy/vc_version.py", max: 64 << 10), let m = vc.firstMatch(of: /\bversion\s*=\s*u?['"]([0-9][^'"]*)['"]/) {
            version = EngineVersion(parsing: String(m.1))
            r.add(id, .version(path: "renpy/vc_version.py", value: String(m.1)), 0.97, .fileContent, "Ren'Py \(m.1)")
        } else if let initFile = ctx.text("renpy/__init__.py", max: 256 << 10) {
            // Digits past Int.max (a hostile file) fail the parse and the version stays unknown.
            if let m = initFile.firstMatch(of: /version_tuple\s*=\s*\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)/),
               let major = Int(m.1), let minor = Int(m.2), let patch = Int(m.3) {
                version = EngineVersion(major: major, minor: minor, patch: patch)
                r.add(id, .version(path: "renpy/__init__.py", value: version!.raw), 0.95, .fileContent, "Ren'Py \(version!.raw)")
            } else if let m = initFile.firstMatch(of: /version\s*=\s*"Ren'Py ([0-9.]+)/) {
                version = EngineVersion(parsing: String(m.1))
                r.add(id, .version(path: "renpy/__init__.py", value: String(m.1)), 0.9, .fileContent, "Ren'Py \(m.1)")
            }
        }
        if version == nil, let sv = ctx.text("game/script_version.txt", max: 4096),
           let m = sv.firstMatch(of: /(\d+)\s*,\s*(\d+)\s*,\s*(\d+)/),
           let major = Int(m.1), let minor = Int(m.2), let patch = Int(m.3) {
            version = EngineVersion(major: major, minor: minor, patch: patch)
            r.add(
                id,
                .version(path: "game/script_version.txt", value: version!.raw),
                0.7,
                .fileContent,
                "Scripts were compiled by Ren'Py \(version!.raw)"
            )
        }

        var generation: EngineGeneration?
        let libs = ctx.children("lib", limit: 64).map { $0.realRel.lowercased() }
        if libs.contains(where: { $0.contains("python3.12") }) {
            generation = .renpyPy312
        } else if let v = version, v.major >= 8 {
            generation = v.minor >= 4 ? .renpyPy312 : .renpyPy39
        } else if libs.contains(where: { $0.contains("python3.9") || $0.contains("py3-") }) {
            generation = .renpyPy39
        } else if libs
            .contains(where: { $0.contains("pythonlib2.7") || $0.contains("py2-") || $0.contains("windows-i686") }) {
            generation = .renpyPy27
        }
        if let g = generation {
            r.add(id, .present(path: "lib"), 0.95, .directoryStructure, "lib/ names a \(Self.pythonName(g)) build")
        }
        if generation == nil, ctx.exists("game/cache/bytecode-312.rpyb") {
            generation = .renpyPy312
        }
        if generation == nil, ctx.exists("game/cache/bytecode-39.rpyb") {
            generation = .renpyPy39
        }
        if generation == nil, let v = version {
            generation = v.major >= 8 ? (v.minor >= 4 ? .renpyPy312 : .renpyPy39) : .renpyPy27
        }
        if let g = generation, let v = version, Self.pythonMismatch(g, v) {
            r.partial.warnings.append(.unknownVersion("lib/ says \(Self.pythonName(g)) but the version is \(v.raw)"))
        }
        if libs.contains(where: { $0.contains("windows") }) {
            r.partial.exportPlatform = .windows
        } else if libs.contains(where: { $0.contains("linux") }) {
            r.partial.exportPlatform = .linux
        } else if libs.contains(where: { $0.contains("mac") || $0.contains("darwin") }) {
            r.partial.exportPlatform = .macos
        }
        if ctx.exists("renpy.wasm") || ctx.exists("renpy.js") {
            r.partial.exportPlatform = .web
        }
        // Only the game's own content: the engine ships renpy/gl2/live2d.py(c) in every full distribution.
        if ctx.entry("game/live2d")?.isDir == true || !ctx.glob("game/*.model3.json", limit: 1).isEmpty {
            r.partial.warnings.append(.live2dRequiresLicensedCore)
        }
        Self.checkArchives(ctx, id: id, into: &r)
        if let orientation = Self.orientation(ctx) {
            r.partial.profileHints["orientation"] = orientation
        }
        r.partial.version = version
        r.partial.generation = generation
        r.partial.saveFamily = .renpySave
        r.partial.entryPoint = "game"
        return r
    }

    /// Standard Ren'Py reads RPA-1.0 (zlib), RPA-2.0, RPA-3.0 and RPA-3.2. Custom archive formats (such as RPA-4.0
    /// paired with desktop-only native extensions in `renpy/`) require the game's own modified desktop engine.
    static func checkArchives(_ ctx: ScanContext, id: DetectorID, into r: inout DetectorReport) {
        for ext in ctx.glob("renpy/*.pyd", limit: 4) + ctx.glob("renpy/*.so", limit: 4) {
            r.add(id, .present(path: ext.realRel), 0.95, .fileName, "\(ext.realRel) is a desktop-only native Python extension")
        }
        for rpa in ctx.glob("game/*.rpa", limit: 16) {
            guard let header = ctx.header(rpa.realRel, bytes: 8), header.count >= 2 else { continue }
            let isStandard = header.starts(with: "RPA-3.0 ".utf8)
                || header.starts(with: "RPA-3.2 ".utf8)
                || header.starts(with: "RPA-2.0 ".utf8)
                || (header[header.startIndex] == 0x78 && header[header.startIndex + 1] == 0x9C)
            guard !isStandard else { continue }
            let printable = header.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
            let format = printable
                ? (String(bytes: header, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "custom format")
                : "custom format"
            r.add(
                id,
                .magic(path: rpa.realRel, bytes: format),
                0.97,
                .fileMagic,
                "\(rpa.realRel) uses unsupported archive format \(format)"
            )
            if r.unsupported == nil {
                r.unsupported = "This Ren'Py game packs its files in a custom archive format (\(format)) "
                    + "that requires its modified desktop engine and cannot run on iPhone."
            }
        }
    }

    static func pythonName(_ g: EngineGeneration) -> String { g == .renpyPy27 ? "Python 2.7" : g == .renpyPy39 ? "Python 3.9" :
        "Python 3.12"
    }

    static func pythonMismatch(_ g: EngineGeneration, _ v: EngineVersion) -> Bool {
        switch g {
        case .renpyPy27: v.major >= 8
        case .renpyPy39: v.major < 8 || v.minor >= 4
        case .renpyPy312: v.major < 8 || v.minor < 4
        default: false
        }
    }

    /// The game's own name when its options script ships as source (`define config.name = _("Sample")`), else
    /// the launcher a distribution names after the build; nil leaves the folder name.
    static func title(_ ctx: ScanContext) -> String? {
        if let options = ctx.text("game/options.rpy", max: 256 << 10),
           // Unicode-scalar matching: in grapheme semantics `\r\n` is one cluster != `\n`, so an empty `""` on CRLF
           // files swallowed lines across options.rpy up to the next quote.
           let m = options.firstMatch(
               of: /define\s+config\.name\s*=\s*_?\(?\s*u?(?:"((?:[^"\\\r\n]|\\.)*)"|'((?:[^'\\\r\n]|\\.)*)')/
                   .matchingSemantics(.unicodeScalar)
           ) {
            let raw = (m.1 ?? m.2).map(String.init) ?? ""
            let cleaned = raw.replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\'"#, with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        if let launcher = ctx.glob("*.py", limit: 4).map(\.realRel)
            .first(where: { !$0.contains("/") && $0.lowercased() != "renpy.py" }) {
            // A distribution names its launchers after the build (SampleBuild.py/.exe/.sh); a compiled-only game is
            // better called that than by its folder or a README beside it.
            let stem = (launcher as NSString).deletingPathExtension
            return stem.replacing(/([a-z])([A-Z])/) { "\($0.1) \($0.2)" }.replacing(/[_-]+/, with: " ")
        }

        return nil
    }

    /// Reads `gui.init(w, h)` or `config.screen_width`/`config.screen_height` so portrait VNs stay portrait.
    static func orientation(_ ctx: ScanContext) -> String? {
        for path in ["game/gui.rpy", "game/options.rpy"] {
            guard let text = ctx.text(path, max: 256 << 10) else { continue }
            if let m = text.firstMatch(of: /gui\.init\s*\(\s*(\d+)\s*,\s*(\d+)\s*\)/),
               let w = Int(m.1), let h = Int(m.2), w > 0, h > 0, w != h {
                return w < h ? "portrait" : "landscape"
            }
            if let wm = text.firstMatch(of: /config\.screen_width\s*=\s*(\d+)/),
               let hm = text.firstMatch(of: /config\.screen_height\s*=\s*(\d+)/),
               let w = Int(wm.1), let h = Int(hm.1), w > 0, h > 0, w != h {
                return w < h ? "portrait" : "landscape"
            }
        }
        return nil
    }
}
