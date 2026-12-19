import Testing
@testable import FilmTemplateKit

struct FilmTemplateCatalogTests {
    @Test("The empty catalog does not advertise any template groups")
    func noGuidedTemplates() {
        #expect(FilmTemplateCatalog.all.isEmpty)
        #expect(FilmTemplateCatalog.grouped.isEmpty)
        #expect(FilmTemplateCatalog.template(id: "unknown") == nil)
    }
}
