import Foundation
import SwiftUI

/// v1: FREE APP — NO IN-APP PURCHASE.
///
/// Every feature is unlocked in v1: all pen styles and colours,
/// all note colours, unlimited groups, reminders and sharing.
///
/// This file is the single place where paywall gating will live
/// if the user adds IAP later. Nothing else in the app checks
/// "is this paid?" directly — views ask this gate.
///
/// TODO (post-v1, when IAP is added):
///   1. Add a StoreManager (ObservableObject, @MainActor) using
///      StoreKit 2: `Product.products(for: ["premium_unlock"])`,
///      `product.purchase()`, `AppStore.sync()` for restore, and
///      `Transaction.currentEntitlements` to derive `isPremium`.
///   2. Change `isPremium` below from a constant `true` to the
///      StoreManager's entitlement state.
///   3. Add a `Configuration.storekit` file with a non-consumable
///      product `premium_unlock`, and a PaywallView. Only then add
///      any purchase UI, price, or Restore Purchases button.
///   4. Create the matching `premium_unlock` non-consumable product
///      in App Store Connect under the app's real bundle ID.
///   Do NOT fake purchases, forge receipts, or bypass StoreKit.
@MainActor
final class PremiumGate: ObservableObject {
    /// v1: always unlocked. See TODO above for the StoreKit 2 plug-in point.
    @Published var isPremium: Bool = true

    /// Convenience checks used by the editor / group manager.
    /// They all return true in v1; they exist so later gating
    /// needs no call-site changes.
    func canUsePenStyle() -> Bool { isPremium }
    func canUseNoteColor(_ color: NoteColor) -> Bool { isPremium }
    func canCreateAnotherGroup(currentCount: Int) -> Bool { isPremium }
    func canUseReminders() -> Bool { isPremium }
    func canShare() -> Bool { isPremium }
}
