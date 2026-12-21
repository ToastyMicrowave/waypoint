import SwiftUI

/// One-tap saved places above the control panel: tap a chip and Waypoint moves
/// there straight away (pin, recenter, Start). Long-press for Saved Places to edit.
struct QuickPlacesBar: View {
    @Environment(AppModel.self) private var model
    var onManage: () -> Void

    var body: some View {
        if !model.places.places.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.places.places) { place in
                        let active = model.status.activeCoordinate == place.coordinate
                        Button {
                            Task { await model.go(to: place) }
                        } label: {
                            Label(place.name, systemImage: active ? "location.fill" : "star.fill")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(active ? AnyShapeStyle(.green.opacity(0.25)) : AnyShapeStyle(.regularMaterial),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(model.status.isBusy)
                        .contextMenu {
                            Button("Edit saved places", systemImage: "pencil") { onManage() }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}
