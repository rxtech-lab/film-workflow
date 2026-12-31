import UniformTypeIdentifiers

extension UTType {
    // Older installs export only .rxfilmstudio for the original identifier.
    // Give .flowcycut its own declaration so either app can be registered first.
    static let flowcyCutProject = UTType(exportedAs: "rxlab.flowcycut.project", conformingTo: .package)
    static let readableFilmProjects: [UTType] = [
        .flowcyCutProject,
        UTType(exportedAs: "rxlab.film-workflow.project", conformingTo: .package)
    ]

    /// Drag payload for footage moving from the library onto the timeline.
    static let rxFootage = UTType(exportedAs: "rxlab.film-workflow.footage", conformingTo: .data)
}
