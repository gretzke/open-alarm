import SwiftUI

enum MainTab: Hashable {
    case alarm
    case settings
}

struct MainTabView: View {
    @Binding var destination: AppRoutePolicy.Destination?
    var onPresentNapBedside: (UUID) -> Void = { _ in }
    @State private var selectedTab: MainTab = .alarm

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(value: MainTab.alarm) {
                AlarmHomeView(destination: $destination, onPresentNapBedside: onPresentNapBedside)
            } label: {
                Label(L10n.tabAlarm, systemImage: "alarm.fill")
            }

            Tab(value: MainTab.settings) {
                SettingsHomeView()
            } label: {
                Label(L10n.tabSettings, systemImage: "gearshape.fill")
            }
        }
        .onChange(of: destination, initial: true) { _, target in
            if target != nil { selectedTab = .alarm }
        }
        .tint(OAColor.actionCyan)
        .background(OAColor.background.ignoresSafeArea())
    }
}

#Preview {
    MainTabView(destination: .constant(nil))
        .environmentObject(AlarmStore())
}
