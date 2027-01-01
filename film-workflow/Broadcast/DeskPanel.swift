import SwiftUI

/// Shared measurements, so the monitors, panels and rows keep concentric corners.
enum DeskMetrics {
    static let margin: CGFloat = 14
    static let gap: CGFloat = 10
    static let panelRadius: CGFloat = 16
    static let panelInset: CGFloat = 7
    static let rowRadius: CGFloat = panelRadius - panelInset
    /// Small, because a monitor must show the corners of the picture.
    static let monitorRadius: CGFloat = 6
    static let tallyHeight: CGFloat = 22
}

/// A titled column of the desk's glass tray. Controls inside use plain fills: glass
/// on glass loses its edges and makes the labels harder to read.
struct DeskPanel<Accessory: View, Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(title).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                accessory()
            }
            .padding(.leading, 14).padding(.trailing, 9).frame(height: 40)
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

extension View {
    func deskRow(selected: Bool) -> some View {
        padding(.horizontal, 9).padding(.vertical, 7)
            .background(selected ? Color.accentColor.opacity(0.2) : .clear,
                        in: .rect(cornerRadius: DeskMetrics.rowRadius))
            .contentShape(.rect(cornerRadius: DeskMetrics.rowRadius))
    }
}
