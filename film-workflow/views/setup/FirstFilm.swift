import Foundation

/// The film setup makes: a name, a file in Movies and one agent request.
@MainActor
enum FirstFilm {
    enum Idea: String, CaseIterable, Identifiable {
        case moon, birthday, pet, hello

        var id: String { rawValue }

        var title: String {
            switch self {
            case .moon: String(localized: "A trip to the moon")
            case .birthday: String(localized: "Happy birthday")
            case .pet: String(localized: "My pet’s big day")
            case .hello: String(localized: "Hello, world")
            }
        }

        var systemImage: String {
            switch self {
            case .moon: "moon.stars.fill"
            case .birthday: "birthday.cake.fill"
            case .pet: "pawprint.fill"
            case .hello: "hand.wave.fill"
            }
        }
    }

    /// Movies, except in UI tests, which save somewhere they can clean up.
    static var directory: URL {
        let process = ProcessInfo.processInfo
        if process.arguments.contains("-uiTesting"), let path = process.environment["FLOWCYCUT_SETUP_FILMS"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// Creates the film and hands the idea to the agent. Returns the film to open.
    static func make(_ idea: String) throws -> URL {
        try make(idea, in: directory) { MarketplaceAgentLauncher.start(title: $0, instruction: $1, document: $2) }
    }

    static func make(_ idea: String, in directory: URL,
                     ask: (_ title: String, _ instruction: String, _ document: ProjectDocument) -> Void) throws -> URL {
        let url = availableURL(for: idea, in: directory)
        let document = try ProjectDocumentController.shared.createDocument(at: url)
        ask(idea, instruction(for: idea), document)
        return url
    }

    /// Shown in the thread as the user's own message, so it reads like one.
    /// It rules out paid generation: a first try should be quick and cheap.
    static func instruction(for idea: String) -> String {
        String(localized: """
        Make my first video: “\(idea)”. Keep it about 10 seconds long, bright and simple, with moving shapes and a few big words. \
        Build it as a Remotion composition and put it on the timeline of a new sequence. \
        Don’t generate images, video, voices or music. When it’s ready, tell me in one short sentence how to play it.
        """)
    }

    /// Never overwrites: a second “Happy birthday” becomes “Happy birthday 2”.
    static func availableURL(for idea: String, in directory: URL) -> URL {
        let name = String(idea.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.newlines))
            .joined(separator: "-").prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        func url(_ name: String) -> URL {
            ProjectDocumentController.sanitized(directory.appendingPathComponent(name.isEmpty ? String(localized: "Untitled Film") : name))
        }
        var candidate = url(name)
        let base = candidate.deletingPathExtension().lastPathComponent
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url("\(base) \(number)")
            number += 1
        }
        return candidate
    }
}
