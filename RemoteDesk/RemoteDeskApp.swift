import SwiftUI

@main
struct RemoteDeskApp: App {
    @State private var store = HostStore()
    @State private var discovery = BonjourDiscovery()

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environment(store)
                .environment(discovery)
        }
    }
}
