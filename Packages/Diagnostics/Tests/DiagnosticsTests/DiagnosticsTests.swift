import Diagnostics
import Foundation
import Testing

@Suite("Diagnostics logging")
struct DiagnosticsTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("op-diag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("FileLogSink preserves FIFO order with zero dropped lines under concurrent writes")
    func fifoAndZeroDrops() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = SessionID(rawValue: UUID())
        OPLog.beginSession(session, directory: dir)
        for i in 0 ..< 500 {
            OPLog.log(.runtime, .info, "seq=\(i)", session: session)
        }
        await OPLog.endSession(session)

        let logURL = dir.appendingPathComponent("host.log")
        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 500)
        for (idx, line) in lines.enumerated() {
            #expect(line.hasSuffix("\tseq=\(idx)"))
        }
    }

    @Test("Active session routes package logs without an explicit session parameter")
    func activeSessionRouting() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = SessionID(rawValue: UUID())
        OPLog.beginSession(session, directory: dir)
        OPLog.activeSession = session
        OPLog.log(.web, .error, "package error without session")
        await OPLog.endSession(session)

        #expect(OPLog.activeSession == nil)
        let content = try String(contentsOf: dir.appendingPathComponent("host.log"), encoding: .utf8)
        #expect(content.contains("\terror\tweb\tpackage error without session"))
    }

    @Test("OPLog.redact scrubs home directory paths")
    func redactsHomePrefix() {
        let home = NSHomeDirectory()
        let raw = "failed opening \(home)/Documents/SecretGame/save.rvdata2"
        let clean = OPLog.redact(raw)
        #expect(!clean.contains(home))
        #expect(clean == "failed opening <app>/Documents/SecretGame/save.rvdata2")
    }
}
