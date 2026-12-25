import SwiftUI

@main
struct OranpageApp: App {
    @StateObject private var library = Library()
    @AppStorage("appearance") private var appearance = 0
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            ContentView()
                .id(library.generation)
                .environmentObject(library)
                .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
                .tint(.primary)
                #if os(macOS)
                .frame(minWidth: 760, minHeight: 510)
                #endif
        }
        .onChange(of: phase) { value in
            if value != .active { library.flush() }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 800)
        .commands { SidebarCommands() }
        #endif
        #if os(macOS)
        Settings {
            Preferences().environmentObject(library).tint(.primary)
                .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
        }
        #endif
    }
}
