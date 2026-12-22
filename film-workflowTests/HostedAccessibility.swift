import AppKit
import Testing

/// SwiftUI's virtual accessibility nodes expose accessibility selectors without
/// declaring NSAccessibilityProtocol conformance. Traverse both kinds of node.
@MainActor
struct HostedAccessibilityElement {
    let object: NSObject
    private var modern: (any NSAccessibilityProtocol)? { object as? any NSAccessibilityProtocol }
    func property(_ name: String) -> Any? {
        guard object.responds(to: NSSelectorFromString(name)) else { return nil }
        return object.value(forKey: name)
    }
    func accessibilityIdentifier() -> String? {
        modern?.accessibilityIdentifier() ?? property("accessibilityIdentifier") as? String ?? object.accessibilityAttributeValue(.init(rawValue: "AXIdentifier")) as? String
    }
    func accessibilityLabel() -> String? {
        if let label = modern?.accessibilityLabel() ?? property("accessibilityLabel") as? String
            ?? object.accessibilityAttributeValue(.description) as? String {
            return label
        }
        // Native SwiftUI menus can expose their spoken label as an attributed AX title.
        let title = property("accessibilityTitle") ?? object.accessibilityAttributeValue(.title)
        return (title as? NSAttributedString)?.string ?? title as? String
    }
    func accessibilityValue() -> Any? { modern?.accessibilityValue() ?? property("accessibilityValue") ?? object.accessibilityAttributeValue(.value) }
    func accessibilityRole() -> NSAccessibility.Role? {
        modern?.accessibilityRole() ?? (object.accessibilityAttributeValue(.role) as? String).map(NSAccessibility.Role.init(rawValue:))
    }
    func accessibilityFrame() -> NSRect {
        if let modern { return modern.accessibilityFrame() }
        if let frame = property("accessibilityFrame") as? NSValue { return frame.rectValue }
        let point = (object.accessibilityAttributeValue(.position) as? NSValue)?.pointValue ?? .zero
        let size = (object.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue ?? .zero
        return NSRect(origin: point, size: size)
    }
    func accessibilityPerformPress() -> Bool {
        if let modern { return modern.accessibilityPerformPress() }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        if object.responds(to: selector), let method = object.method(for: selector) {
            typealias Press = @convention(c) (AnyObject, Selector) -> Bool
            return unsafeBitCast(method, to: Press.self)(object, selector)
        }
        guard object.accessibilityActionNames().contains(.press) else { return false }
        object.accessibilityPerformAction(.press)
        return true
    }
}

@MainActor
func hostedAccessibilityDescendants(_ value: Any) -> [HostedAccessibilityElement] {
    var visited: Set<ObjectIdentifier> = []
    func walk(_ value: Any, depth: Int) -> [HostedAccessibilityElement] {
        guard depth < 25, let object = value as? NSObject,
              visited.insert(ObjectIdentifier(object)).inserted else { return [] }
        let element = HostedAccessibilityElement(object: object)
        let children = (element.property("accessibilityChildren") as? [Any] ?? object.accessibilityAttributeValue(.children) as? [Any] ?? [])
            + (element.property("accessibilityContents") as? [Any] ?? object.accessibilityAttributeValue(.contents) as? [Any] ?? [])
            + (element.property("accessibilityVisibleChildren") as? [Any] ?? object.accessibilityAttributeValue(.visibleChildren) as? [Any] ?? [])
        return [HostedAccessibilityElement(object: object)] + children.flatMap { walk($0, depth: depth + 1) }
    }
    return walk(value, depth: 0)
}

/// A SwiftUI menu picker can be a virtual accessibility node with no
/// NSPopUpButton in the hosting view. Open that specific control and use
/// its actual menu actions, including the picker’s SwiftUI binding.
@MainActor
@discardableResult
func chooseHostedMenuItem(_ title: String, picker identifier: String, in view: NSView) async throws -> NSMenu {
    let picker = try #require(hostedAccessibilityDescendants(view).first {
        $0.accessibilityIdentifier() == identifier
    }, "Expected picker \(identifier)")
    @MainActor final class MenuCapture { var menu: NSMenu? }
    let opened = MenuCapture()
    let observer = NotificationCenter.default.addObserver(
        forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
    ) { notification in
        guard let menu = notification.object as? NSMenu else { return }
        MainActor.assumeIsolated {
            opened.menu = menu
            menu.cancelTrackingWithoutAnimation()
        }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    try #require(picker.accessibilityPerformPress())
    for _ in 0..<60 where opened.menu == nil { try await Task.sleep(for: .milliseconds(25)) }
    let menu = try #require(opened.menu, "No menu opened for \(identifier)")
    let index = try #require(menu.items.firstIndex { $0.title == title && $0.isEnabled && !$0.isHidden },
                             "Expected \(title) in \(identifier), found \(menu.items.map(\.title))")
    menu.performActionForItem(at: index)
    return menu
}
