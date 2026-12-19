/// Built-in templates. Marketplace templates are installed separately.
public enum FilmTemplateCatalog {
    public static let all: [FilmTemplate] = []

    /// Templates by group, in the group's declaration order, skipping empty
    /// groups so the gallery has no blank sections.
    public static var grouped: [(group: FilmTemplateGroup, templates: [FilmTemplate])] {
        FilmTemplateGroup.allCases.compactMap { group in
            let templates = all.filter { $0.group == group }
            return templates.isEmpty ? nil : (group, templates)
        }
    }

    public static func template(id: String) -> FilmTemplate? {
        all.first { $0.id == id }
    }
}
