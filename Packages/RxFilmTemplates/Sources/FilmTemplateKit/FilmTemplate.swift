/// Information used to display and search for a template.
public struct FilmTemplate: Identifiable, Hashable, Sendable {
    public let id: String
    public let group: FilmTemplateGroup
    public let title: String
    public let summary: String
    /// SF Symbol for the gallery card.
    public let systemImage: String
    /// What to search the marketplace for, in ranked order.
    public let marketplaceQueries: [String]

    public init(
        id: String,
        group: FilmTemplateGroup,
        title: String,
        summary: String,
        systemImage: String,
        marketplaceQueries: [String]
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.summary = summary
        self.systemImage = systemImage
        self.marketplaceQueries = marketplaceQueries
    }
}

/// The gallery's sections. New groups are added here as templates arrive.
public enum FilmTemplateGroup: String, CaseIterable, Hashable, Sendable {
    case marketing
    case social
    case product

    public var title: String {
        switch self {
        case .marketing: "Marketing"
        case .social: "Social"
        case .product: "Product"
        }
    }

    public var summary: String {
        switch self {
        case .marketing: "Introduce a company or a campaign."
        case .social: "Short films built for a feed."
        case .product: "Show a product in use."
        }
    }
}
