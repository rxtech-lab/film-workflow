#if os(macOS)
import CryptoKit
import Darwin
import Foundation

public struct RuntimeInstallProgress: Sendable {
    public enum Phase: Sendable { case resolving, downloading, finalizing }
    public let phase: Phase
    public let downloadedBytes: Int64
    public let expectedBytes: Int64?

    public var fraction: Double? {
        if phase == .finalizing { return 1 }
        guard let expectedBytes, expectedBytes > 0 else { return nil }
        return min(Double(downloadedBytes) / Double(expectedBytes), 1)
    }

    public init(phase: Phase, downloadedBytes: Int64 = 0, expectedBytes: Int64? = nil) {
        self.phase = phase
        self.downloadedBytes = downloadedBytes
        self.expectedBytes = expectedBytes
    }
}

private extension CLIAccountProvider {
    var npmPackage: String { self == .codex ? "@openai/codex" : "@anthropic-ai/claude-code" }
}

extension AgentManagementService {
    private struct Manifest: Decodable {
        struct Distribution: Decodable {
            let tarball: URL
            let integrity: String?
        }
        let version: String
        let optionalDependencies: [String: String]?
        let dist: Distribution
    }

    public func runtimeVersions(_ provider: CLIAccountProvider) async throws -> [String] {
        struct Metadata: Decodable {
            struct Release: Decodable {}
            let versions: [String: Release]
        }
        let versions: Metadata = try await npmDocument(package: provider.npmPackage)
        let stable = versions.versions.keys.filter {
            $0.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
        }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        guard !stable.isEmpty else { throw AgentManagementError.invalid("No published runtime versions were found.") }
        return stable
    }

    /// Prefer the vendor's signed-by-digest platform archive. Older packages use npm.
    /// Keep the launch path stable across upgrades and replace only a verified staging tree.
    public func installRuntime(_ provider: CLIAccountProvider, path: String, version: String = "latest",
                               progress: (@Sendable (RuntimeInstallProgress) -> Void)? = nil) async throws -> String {
        guard version == "latest" || version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?$"#,
                                                  options: .regularExpression) != nil else {
            throw AgentManagementError.invalid("Choose a published runtime version.")
        }
        guard installingRuntimes.insert(provider).inserted else {
            throw AgentManagementError.invalid("An installation for this runtime is already running.")
        }
        defer { installingRuntimes.remove(provider) }
        progress?(RuntimeInstallProgress(phase: .resolving))
        let manifest: Manifest = try await npmDocument(package: provider.npmPackage, version: version)
        let runtimes = root.appendingPathComponent("runtimes")
        let staging = runtimes.appendingPathComponent("\(provider.rawValue)-staging-\(UUID().uuidString)")
        let files = FileManager.default
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }

        progress?(RuntimeInstallProgress(phase: .downloading))
        #if arch(arm64)
        let platform = "darwin-arm64"
        #else
        let platform = "darwin-x64"
        #endif
        if let (name, spec) = manifest.optionalDependencies?.first(where: { $0.key.hasSuffix("-" + platform) }) {
            let target: Manifest
            if spec.hasPrefix("npm:") {
                let alias = spec.dropFirst(4)
                guard let separator = alias.lastIndex(of: "@"), separator > alias.startIndex else {
                    throw AgentManagementError.invalid("Invalid macOS package alias.")
                }
                target = try await npmDocument(package: String(alias[..<separator]), version: String(alias[alias.index(after: separator)...]))
            } else {
                target = try await npmDocument(package: name, version: spec)
            }
            try await installNative(provider, dist: target.dist, staging: staging, path: path, progress: progress)
        } else {
            _ = try await AgentCommand.run("/usr/bin/env", arguments: [
                "npm", "install", "--prefix", staging.path, "--no-audit", "--no-fund", "--",
                try Self.pinnedPackage(provider.npmPackage, version: manifest.version, npm: true)
            ], path: path, timeout: 300)
        }

        let launcher = staging.appendingPathComponent("node_modules/.bin/\(provider.rawValue)").resolvingSymlinksInPath()
        guard launcher.path.hasPrefix(staging.resolvingSymlinksInPath().path + "/"),
              files.isExecutableFile(atPath: launcher.path) else {
            throw AgentManagementError.invalid("The downloaded runtime is missing its executable.")
        }
        try Task.checkCancellation()
        progress?(RuntimeInstallProgress(phase: .finalizing))
        let destination = runtimes.appendingPathComponent(provider.rawValue)
        if files.fileExists(atPath: destination.path) {
            // Both directories are on the same volume. A swap leaves the old release at staging.
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try files.moveItem(at: staging, to: destination)
        }
        return runtimePath(provider)
    }

    private func npmDocument<T: Decodable>(package: String, version: String? = nil) async throws -> T {
        var url = URL(string: "https://registry.npmjs.org")!.appending(component: package)
        if let version { url.append(component: version) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if version == nil { request.setValue("application/vnd.npm.install-v1+json", forHTTPHeaderField: "Accept") }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AgentManagementError.invalid("Could not load release information for \(package).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func installNative(_ provider: CLIAccountProvider, dist: Manifest.Distribution, staging: URL,
                               path: String, progress: (@Sendable (RuntimeInstallProgress) -> Void)?) async throws {
        guard dist.tarball.scheme == "https", dist.tarball.host == "registry.npmjs.org",
              let integrity = dist.integrity, integrity.hasPrefix("sha512-") else {
            throw AgentManagementError.invalid("The macOS release has no verified download.")
        }
        let delegate = RuntimeDownloadDelegate(report: progress)
        let (file, response) = try await session.download(from: dist.tarball, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AgentManagementError.invalid("Could not download the macOS runtime.")
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard "sha512-" + Data(SHA512.hash(data: data)).base64EncodedString() == integrity else {
            throw AgentManagementError.invalid("The runtime download checksum did not match.")
        }
        try Task.checkCancellation()
        _ = try await AgentCommand.run("/usr/bin/tar", arguments: ["-xzf", file.path, "-C", staging.path], path: path, timeout: 180)
        #if arch(arm64)
        let vendor = "package/vendor/aarch64-apple-darwin"
        #else
        let vendor = "package/vendor/x86_64-apple-darwin"
        #endif
        let candidates = provider == .claude ? ["package/claude"] : ["\(vendor)/bin/codex", "\(vendor)/codex/codex"]
        guard let executable = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: staging.appendingPathComponent($0).path)
        }) else { throw AgentManagementError.invalid("The macOS package is missing the runtime executable.") }
        let bin = staging.appendingPathComponent("node_modules/.bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent(provider.rawValue).path,
                                                   withDestinationPath: "../../" + executable)
    }
}

private final class RuntimeDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let report: (@Sendable (RuntimeInstallProgress) -> Void)?

    init(report: (@Sendable (RuntimeInstallProgress) -> Void)?) { self.report = report }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        report?(RuntimeInstallProgress(phase: .downloading, downloadedBytes: totalBytesWritten,
                                       expectedBytes: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
#endif
