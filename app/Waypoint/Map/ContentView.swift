import MapKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @StateObject private var search = PlaceSearch()
    @State private var showPlaces = false
    @State private var importingGPX = false
    @State private var gpxError: String?

    var body: some View {
        @Bindable var model = model

        MapReader { proxy in
            Map(position: $model.camera) {
                UserAnnotation()
                if let route = model.route {
                    MapPolyline(coordinates: route.points.map(\.clCoordinate))
                        .stroke(.blue, lineWidth: 4)
                }
                if let active = model.status.activeCoordinate, active != model.pin {
                    // Where the phone currently thinks it is, if the pin has since moved.
                    Marker("Simulated", systemImage: "location.fill", coordinate: active.clCoordinate)
                        .tint(.green)
                }
                if let pin = model.pin {
                    Marker(model.pinTitle ?? "Target", coordinate: pin.clCoordinate)
                        .tint(.red)
                }
            }
            .mapControls {
                MapUserLocationButton()
                MapCompass()
                MapScaleView()
            }
            .onTapGesture { point in
                if let cl = proxy.convert(point, from: .local) {
                    model.dropPin(at: Coordinate(cl))
                }
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                search.bias(to: context.region)
            }
        }
        .safeAreaInset(edge: .top) {
            HStack(alignment: .top) {
                SearchBar(search: search) { coord, name in
                    model.dropPin(at: coord, title: name, recenter: true)
                }
                Menu {
                    Button("Saved Places", systemImage: "star") { showPlaces = true }
                    Button("Import GPX Route…", systemImage: "point.topleft.down.to.point.bottomright.curvepath") { importingGPX = true }
                    Button("Setup", systemImage: "gearshape") { model.showSetup = true }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 20, height: 20)
                        .padding(12)
                        .background(.regularMaterial, in: Circle())
                }
                .accessibilityLabel("Menu")
            }
            .padding(.horizontal)
        }
        .sheet(isPresented: $model.showSetup) { SetupView() }
        .sheet(isPresented: $showPlaces) { PlacesView() }
        .fileImporter(isPresented: $importingGPX, allowedContentTypes: [.init(filenameExtension: "gpx") ?? .xml, .xml]) { res in
            do { try model.loadRoute(from: try res.get()) } catch { gpxError = error.localizedDescription }
        }
        .alert("Couldn't load route", isPresented: Binding(get: { gpxError != nil }, set: { if !$0 { gpxError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(gpxError ?? "") }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                QuickPlacesBar { showPlaces = true }
                ControlPanel()
                    .padding(.horizontal)
            }
            .padding(.bottom, 8)
        }
        .onAppear { model.onLaunch() }
    }
}

#Preview {
    ContentView()
        .environment(AppModel(service: StubLocationService()))
}
