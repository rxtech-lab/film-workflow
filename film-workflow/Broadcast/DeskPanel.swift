import SwiftUI

/// Shared measurements, so the monitors, panels and rows keep concentric corners.
enum DeskMetrics {
    static let margin: CGFloat = 16
    static let gap: CGFloat = 12
    static let panelRadius: CGFloat = 20
    static let panelInset: CGFloat = 8
    static let rowRadius: CGFloat = panelRadius - panelInset
    static let monitorRadius: CGFloat = 16
    static let tallyHeight: CGFloat = 28
}

/// A floating glass panel. Controls inside use plain fills: glass on glass
/// loses its edges and makes the labels harder to read.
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
            .padding(.leading, 16).padding(.trailing, 12).frame(height: 46)
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipShape(.rect(cornerRadius: DeskMetrics.panelRadius))
        .glassEffect(.regular, in: .rect(cornerRadius: DeskMetrics.panelRadius))
    }
}

extension View {
    func deskRow(selected: Bool) -> some View {
        padding(.horizontal, 10).padding(.vertical, 9)
            .background(selected ? Color.primary.opacity(0.1) : .clear,
                        in: .rect(cornerRadius: DeskMetrics.rowRadius))
            .contentShape(.rect(cornerRadius: DeskMetrics.rowRadius))
    }
}
