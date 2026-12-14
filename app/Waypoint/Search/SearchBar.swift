import MapKit
import SwiftUI

struct SearchBar: View {
    @ObservedObject var search: PlaceSearch
    var onPick: (Coordinate, String?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search a place or paste lat, lon", text: $search.query)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit(submit)
                if !search.query.isEmpty {
                    Button { search.reset() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)

            if focused, let coord = search.parsedCoordinate {
                Divider()
                row(title: "Go to coordinates", subtitle: coord.formatted) {
                    finish(coord, nil)
                }
            } else if focused, !search.suggestions.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(search.suggestions, id: \.self) { s in
                            row(title: s.title, subtitle: s.subtitle) {
                                Task {
                                    if let hit = await search.resolve(s) {
                                        finish(hit.0, hit.1)
                                    }
                                }
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 280)
            }

            if let error = search.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red).padding(8)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 4, y: 2)
    }

    private func row(title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func submit() {
        if let coord = search.parsedCoordinate {
            finish(coord, nil)
        } else if let first = search.suggestions.first {
            Task {
                if let hit = await search.resolve(first) { finish(hit.0, hit.1) }
            }
        }
    }

    private func finish(_ coord: Coordinate, _ name: String?) {
        focused = false
        search.reset()
        onPick(coord, name)
    }
}
