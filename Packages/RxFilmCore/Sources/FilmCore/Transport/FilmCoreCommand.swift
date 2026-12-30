import Foundation
import Darwin
import FilmCoreProtocol
import MachO

@MainActor
public enum FilmCoreCommand {
    public static func run(_ arguments: [String]) async -> Int32 {
        // Foundation derives Bundle.main from the launch path. Enter the
        // actual bundle before using preferences, resources or the updater.
        if let launch = try? launchURL() {
            let resolved = launch.resolvingSymlinksInPath()
            if launch.path != resolved.path {
                guard let path = strdup(resolved.path) else { return 1 }
                defer { free(path) }
                var argv = Array(UnsafeBufferPointer(start: CommandLine.unsafeArgv, count: Int(CommandLine.argc) + 1))
                argv[0] = path
                execv(path, &argv)
                perror("filmstudio-core")
                return 1
            }
        }
        // Only this descriptor is allowed to carry protocol messages.
        let fd = dup(STDOUT_FILENO)
        guard fd >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { return 1 }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        signal(SIGPIPE, SIG_IGN)
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let options = try CommandOptions(arguments)
            #if DEBUG
            if let resources = options.resources ?? ProcessInfo.processInfo.environment["FILMSTUDIO_RESOURCES_DIR"] {
                let url = URL(fileURLWithPath: resources, isDirectory: true).standardizedFileURL
                guard Bundle(url: url.appendingPathComponent("MotionSwift_MotionCompiler.bundle")) != nil else {
                    throw RPCError.invalidParams("Missing MotionSwift_MotionCompiler.bundle in resources directory")
                }
                setenv("FILMSTUDIO_RESOURCES_DIR", url.path, 1)
                // SwiftPM's generated accessor reads this before Bundle.main in Debug.
                setenv("PACKAGE_RESOURCE_BUNDLE_PATH", url.path, 1)
            }
            #else
            guard options.resources == nil else {
                throw RPCError.invalidParams("--resources-dir is only supported in Debug builds")
            }
            #endif
            switch options.mode {
            case .version:
                try write(.object(["coreVersion": .string(FilmProtocol.coreVersion),
                                   "protocolVersion": .string(FilmProtocol.version),
                                   "distribution": .string(CoreUpdater.standalone ? "standalone" : "embedded")]), to: output)
            case .update(let action):
                try write(try await CoreUpdater.run(action), to: output)
            case .schema: try write(FilmMethod.schema, to: output)
            case .help:
                try write(.object([
                    "commands": .array(FilmMethod.all.filter { $0.name != "initialize" && $0.name != "auth.setToken" }
                        .map { .string($0.command.joined(separator: " ")) } + [.string("film import-portable-sequence")]),
                    "usage": .string("filmstudio-core <command> --film <path> [--json] [--params '{...}'] | serve --stdio | mcp --film <path> | mcp --desktop [--port 7711] | schema | --version | check-update | update [--auto on|off]")
                ]), to: output)
            case let .importPortable(source, sequence, destination):
                let importer = try PortableSequenceImport(source: source, sequence: sequence)
                let result = try await importer.write(to: destination, executable: launchURL(), resources: options.resources)
                try write(result, to: output)
            case .desktop(let port):
                await DesktopMCP().run(port: port, output: output)
            case .serve:
                let lease = try CoreUpdateLease(installing: false)
                defer { withExtendedLifetime(lease) {} }
                return try await FilmDaemon(allowAttach: !options.noAttach).run(options: options, output: output)
            case .command, .mcp:
                let client = FilmRPCClient()
                let executable = try launchURL()
                _ = try await client.connect(film: options.film, executable: executable, create: options.create,
                                             initialize: options.initialize, noAttach: options.noAttach,
                                             resources: options.resources)
                do {
                    if case .command(let descriptor) = options.mode {
                        let method = ["film.open", "film.create"].contains(descriptor.name) ? "film.info" : descriptor.name
                        let job = Task { try await client.call(method, params: options.params) }
                        let handlers = [SIGINT, SIGTERM].map { number in
                            signal(number, SIG_IGN)
                            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                            source.setEventHandler { job.cancel() }
                            source.resume()
                            return source
                        }
                        defer { handlers.forEach { $0.cancel() } }
                        let result = try await job.value
                        try await client.disconnect()
                        try write(result, to: output)
                        CoreUpdater.scheduleIfDue(executable: executable)
                    } else {
                        await MCPBridge(client: client, output: output).run()
                        await client.close()
                    }
                } catch {
                    await client.close()
                    throw error
                }
            }
            return 0
        } catch {
            let rpc = RPCError.wrap(error)
            let failure = RPCResponse(id: .null, error: rpc)
            if let data = try? JSONEncoder().encode(failure) { try? output.write(contentsOf: data + [10]) }
            return rpc.exitCode
        }
    }

    /// argv[0] may be only the command name when invoked through PATH. Use
    /// dyld's executable path so the daemon always runs this same binary.
    private static func launchURL() throws -> URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { throw CocoaError(.fileReadUnknown) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
    }

    private static func write(_ value: JSONValue, to handle: FileHandle) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try handle.write(contentsOf: encoder.encode(value) + [10])
    }
}
