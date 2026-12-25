import SwiftUI

/// 手写便签 Modern — v1, free app, no in-app purchase.
/// See PremiumGate.swift for the post-v1 IAP plug-in point.
@main
struct StickiesModernApp: App {
    @StateObject private var store = NoteStore()
    @StateObject private var premiumGate = PremiumGate()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(premiumGate)
                .onAppear {
                    ReminderManager.shared.requestAuthorization()
                    // 夜里 11 点后第一次打开，静默补备完整包（见 NoteStore）。
                    store.maybeRunNightlyPackageBackup()
                }
                // App 进后台也静默备份一次（和退出写字页一样），防丢数据；
                // 变活跃时检查夜间完整包要不要补备。
                .onChange(of: scenePhase) { phase in
                    if phase == .background { store.autoBackup() }
                    if phase == .active { store.maybeRunNightlyPackageBackup() }
                }
        }
    }
}
