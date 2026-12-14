import MapKit
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @StateObject private var search = PlaceSearch()

    var body: some View {
        @Bindable var model = model

        MapReader { proxy in
            Map(position: $model.camera) {
                UserAnnotation()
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
                Button { model.showSetup = true } label: {
                    Image(systemName: "gearshape.fill")
                        .padding(12)
                        .background(.regularMaterial, in: Circle())
                }
                .accessibilityLabel("Setup")
            }
            .padding(.horizontal)
        }
        .sheet(isPresented: $model.showSetup) { SetupView() }
        .safeAreaInset(edge: .bottom) {
            ControlPanel()
                .padding(.horizontal)
                .padding(.bottom, 8)
        }
        .onAppear { model.onLaunch() }
    }
}

#Preview {
    ContentView()
        .environment(AppModel(service: StubLocationService()))
}
