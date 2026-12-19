import SwiftUI

/// Keep the same controls available when the viewer is narrowed between the library and inspector.
struct BlenderCameraControls: View {
    @Bindable var session: BlenderEditorSession
    let pose: BlenderPose

    private static let shutterRates = [24, 25, 30, 48, 50, 60, 100, 120, 125, 250, 500, 1000, 2000, 4000, 8000]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(showValues: true)
            controls(showValues: false)
        }
        .font(.callout.monospacedDigit())
        .lineLimit(1)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }

    private func controls(showValues: Bool) -> some View {
        HStack(spacing: showValues ? 14 : 8) {
            HStack(spacing: 5) {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") {
                    session.editCamera { $0.zoomCamera(by: -0.1) }
                }
                .accessibilityIdentifier("blender.zoom-out")
                .help("Zoom out (−)")
                if showValues {
                    if let span = pose.orthoScale {
                        Text(span, format: .number.precision(.significantDigits(1...4)))
                            .help("Orthographic Scale")
                    } else {
                        Text(verbatim: "\(number(pose.lens)) mm")
                    }
                }
                Button("Zoom In", systemImage: "plus.magnifyingglass") {
                    session.editCamera { $0.zoomCamera(by: 0.1) }
                }
                .accessibilityIdentifier("blender.zoom-in")
                .help("Zoom in (+)")
            }
            Menu {
                Picker("Aperture", selection: Binding(get: { aperture }, set: session.setAperture)) {
                    Text("Depth of Field Off").tag(nil as Double?)
                    ForEach(BlenderEditorSession.apertureStops, id: \.self) { stop in
                        Text(verbatim: "ƒ/\(number(stop))").tag(Optional(stop))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "camera.aperture")
                    if showValues {
                        if let aperture {
                            Text(verbatim: "ƒ/\(number(aperture))")
                        } else {
                            Text("Aperture")
                        }
                    }
                }
            }
            .fixedSize()
            .accessibilityIdentifier("blender.aperture")
            .accessibilityLabel("Aperture")
            .help("Aperture (↑/↓)")

            Menu {
                Picker("Shutter Speed", selection: Binding(get: { session.design.shutterSpeed },
                                                          set: session.setShutterSpeed)) {
                    Text("Motion Blur Off").tag(nil as Double?)
                    ForEach(Self.shutterRates, id: \.self) { rate in
                        Text(verbatim: "1/\(rate) s").tag(Optional(1.0 / Double(rate)))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                    if showValues {
                        if let seconds = session.design.shutterSpeed {
                            Text(verbatim: "1/\(number(1 / seconds)) s")
                        } else {
                            Text("Shutter")
                        }
                    }
                }
            }
            .fixedSize()
            .accessibilityIdentifier("blender.shutter")
            .accessibilityLabel("Shutter Speed")
            .help("Shutter speed controls motion blur for the whole scene")

            Toggle(isOn: $session.pickingFocus) {
                HStack(spacing: 4) {
                    Image(systemName: "scope")
                    if showValues {
                        if pose.usesDepthOfField {
                            Text(verbatim: "\(number(pose.focusDistance ?? BlenderPose.defaultFocusDistance)) m")
                        } else {
                            Text("Focus")
                        }
                    }
                }
            }
            .toggleStyle(.button)
            .accessibilityIdentifier("blender.focus")
            .accessibilityLabel("Pick Focus Point")
            .help("Click a surface in the camera view to set the focus distance")
        }
        .fixedSize()
    }

    private var aperture: Double? {
        pose.usesDepthOfField ? pose.aperture ?? BlenderPose.defaultAperture : nil
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }
}
