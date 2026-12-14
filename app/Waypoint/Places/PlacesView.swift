import SwiftUI

struct PlacesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.places.places.isEmpty {
                    Text("No saved places. Drop a pin and tap the star to save it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.places.places) { p in
                    Button {
                        model.dropPin(at: p.coordinate, title: p.name, recenter: true)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading) {
                            Text(p.name)
                            Text(p.coordinate.formatted).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button("Go") {
                            model.dropPin(at: p.coordinate, title: p.name, recenter: true)
                            Task { await model.start() }
                            dismiss()
                        }
                        .tint(.green)
                    }
                }
                .onDelete { model.places.remove(at: $0) }
                .onMove { model.places.move(from: $0, to: $1) }
            }
            .navigationTitle("Saved Places")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
