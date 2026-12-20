import Foundation
import Testing

/// Owns one mount. Requests are sequential, with one newline-delimited response each.
@MainActor
final class SMBFixture {
    private let process = Process()
    private var launched = false
    private let input = Pipe()
    private let output = Pipe()

    func start(profile: String) async throws -> URL {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", repo.appending(path: "tools/smb/correctness.py").path, profile]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        environment["PATH"] = "/opt/podman/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        launched = true
        let path = try await response()
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let volume = await StorageVolumeDetector.detectProfileAsync(for: root)
        try #require(volume == .networkShare, "Expected the disposable SMB mount at \(path)")
        return root
    }

    private func response() async throws -> String {
        let reader = output.fileHandleForReading
        return try await BlockingIOExecutor.run {
            var data = Data()
            while data.last != 10 {
                let chunk = reader.availableData
                guard !chunk.isEmpty else {
                    throw FixtureError("SMB helper exited. See Xcode console and docs/smb-correctness.md")
                }
                data.append(chunk)
            }
            let line = String(decoding: data.dropLast(), as: UTF8.self)
            if line.hasPrefix("error:") { throw FixtureError(line) }
            return line
        }
    }

    @discardableResult
    func request(_ command: String) async throws -> String {
        try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        return try await response()
    }

    func bytes(_ command: String = "read") async throws -> Data {
        let line = try await request(command)
        return try #require(Data(base64Encoded: line))
    }

    func close() async throws {
        // EOF also releases a paused relay when a test assertion throws.
        guard launched else { return }
        try input.fileHandleForWriting.close()
        await BlockingIOExecutor.run { [process] in process.waitUntilExit() }
        if process.terminationStatus != 0 {
            let message = output.fileHandleForReading.readDataToEndOfFile()
            Issue.record("SMB helper failed. \(String(decoding: message, as: UTF8.self))")
        }
    }

    private nonisolated struct FixtureError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
