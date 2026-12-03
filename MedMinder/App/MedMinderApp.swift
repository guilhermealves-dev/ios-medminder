import SwiftUI

@main
struct MedMinderApp: App {
    @StateObject private var storage = StorageService.shared
    @StateObject private var language = LanguageManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var lastScheduledDate: Date = Date()
    
    init() {
        NotificationManager.shared.requestAuthorization { granted in
            print("MedMinder notifications granted: \(granted)")
            if granted {
                Task { @MainActor in
                    NotificationManager.shared.rescheduleAllReminders(for: StorageService.shared.medications)
                }
            }
        }
    }
    
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(storage)
                .environmentObject(language)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                if !Calendar.current.isDateInToday(lastScheduledDate) {
                    NotificationManager.shared.rescheduleAllReminders(for: storage.medications)
                    lastScheduledDate = Date()
                }
            }
        }
    }
}
