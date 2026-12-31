import AppKit
import Foundation

@MainActor
enum CommandLineInstaller {
    private static let marker = "# FlowcyCut command launcher"

    static func launcher(for executable: URL) -> String {
        let quoted = executable.path.replacingOccurrences(of: "'", with: "'\\''")
        return "#!/bin/sh\n\(marker)\nexec '\(quoted)' \"$@\"\n"
    }

    static func confirmation() -> NSAlert {
        let dialog = NSAlert()
        dialog.messageText = "Install Command-Line Tool?"
        dialog.informativeText = "Install filmstudio-core in ~/.local/bin. Add this folder to your PATH to use the command in Terminal."
        dialog.addButton(withTitle: "Install")
        dialog.addButton(withTitle: "Cancel")
        return dialog
    }

    static func install(executable: URL, directory: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("filmstudio-core")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: target.path) {
            let markers = [marker, "# RxFilmStudio command launcher"]
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let script = try? String(contentsOf: target, encoding: .utf8),
                  markers.contains(where: { script.hasPrefix("#!/bin/sh\n\($0)\n") }) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path])
            }
            try launcher(for: executable).write(to: target, atomically: true, encoding: .utf8)
        } else {
            try Data(launcher(for: executable).utf8).write(to: target, options: .withoutOverwriting)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    }

    static func present() {
        guard confirmation().runModal() == .alertFirstButtonReturn else { return }
        do {
            try install(executable: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/filmstudio-core"),
                        directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin"))
            let success = NSAlert()
            success.messageText = "Command-Line Tool Installed"
            success.informativeText = "Run ~/.local/bin/filmstudio-core --version to check the launcher. Reinstall it if you move the app."
            success.runModal()
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
