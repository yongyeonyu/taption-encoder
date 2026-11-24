import Foundation
import StoreKit

/// The three in-app purchases. Identifiers must match App Store Connect and `Products.storekit`.
/// Prices are set in App Store Connect: 30 $0.99, 120 $2.99, 300 $4.99, unlimited $9.99.
enum StoreProduct: String, CaseIterable, Sendable {
    case stars30 = "com.taption.encoder.stars.30"
    case stars120 = "com.taption.encoder.stars.120"
    case stars300 = "com.taption.encoder.stars.300"
    case lifetimeUnlock = "com.taption.encoder.unlock.lifetime"

    /// Stars a single purchase adds to the wallet. The lifetime unlock adds none: it removes the need.
    var baseStarCount: Int {
        switch self {
        case .stars30: return 30
        case .stars120: return 120
        case .stars300: return 300
        case .lifetimeUnlock: return 0
        }
    }

    /// What analytics may say about a purchase: a size bucket, never the product id.
    var analyticsPackTier: String {
        switch self {
        case .stars30: return "small"
        case .stars120: return "medium"
        case .stars300: return "large"
        case .lifetimeUnlock: return "unlimited"
        }
    }

    static let starPacks: [StoreProduct] = allCases.filter { $0.baseStarCount > 0 }
}

enum PurchaseGrantPolicy {
    /// Extra Stars on the very first Star purchase, whichever pack it is.
    static let firstPurchaseBonus = 10

    static func starsToGrant(for product: StoreProduct, totalPurchasedBefore: Int) -> Int {
        guard product.baseStarCount > 0 else { return 0 }
        let isFirstStarPurchase = totalPurchasedBefore <= 0
        return product.baseStarCount + (isFirstStarPurchase ? firstPurchaseBonus : 0)
    }
}

/// Whether the lifetime unlock is owned. Read synchronously by ad code and the encoding start path,
/// so it is a cached flag; StoreKit's current entitlements are the source of truth and overwrite it.
protocol LifetimeUnlockStoring: Sendable {
    var isUnlocked: Bool { get }
    func setUnlocked(_ unlocked: Bool)
}

/// `@unchecked` because `UserDefaults` is documented thread-safe and the struct holds nothing else mutable.
struct UserDefaultsLifetimeUnlockStore: LifetimeUnlockStoring, @unchecked Sendable {
    static let shared = UserDefaultsLifetimeUnlockStore()
    static let key = "com.taption.encoder.lifetimeUnlock.cached"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isUnlocked: Bool {
        defaults.bool(forKey: Self.key)
    }

    func setUnlocked(_ unlocked: Bool) {
        defaults.set(unlocked, forKey: Self.key)
    }
}

/// The single place the app asks whether the lifetime unlock is owned.
/// Ads and the Star charge read it synchronously; tests swap `store`.
enum LifetimeUnlock {
    // Set once at startup by the app and swapped only by tests (and a debug override) before any
    // concurrent reader exists; the stored value itself is Sendable and UserDefaults is thread-safe.
    nonisolated(unsafe) static var store: LifetimeUnlockStoring = UserDefaultsLifetimeUnlockStore.shared

    static var isActive: Bool {
        store.isUnlocked
    }

    #if DEBUG
    static let debugForceLaunchArgument = "--taption-debug-pro"

    /// Debug builds only: launch with `--taption-debug-pro` to see Unlimited (no ads, infinite
    /// Stars, gold theme) without a purchase. The App Store's entitlement scan can't turn it off.
    static func applyDebugOverrideIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains(debugForceLaunchArgument) else { return }
        store = DebugForcedLifetimeUnlockStore()
        UserDefaultsLifetimeUnlockStore.shared.setUnlocked(true)
    }
    #endif
}

#if DEBUG
private struct DebugForcedLifetimeUnlockStore: LifetimeUnlockStoring {
    var isUnlocked: Bool { true }
    /// Keeps the cached flag on, because banners read it directly through `@AppStorage`.
    func setUnlocked(_ unlocked: Bool) {
        UserDefaultsLifetimeUnlockStore.shared.setUnlocked(true)
    }
}
#endif

extension Notification.Name {
    /// Posted after a transaction that arrived outside a purchase call (Ask to Buy, refund,
    /// another device) changed Stars or the lifetime unlock. The home screen refreshes on it.
    static let purchasesDidChange = Notification.Name("com.taption.encoder.purchasesDidChange")
}

struct StoreProductInfo: Identifiable, Equatable, Sendable {
    let product: StoreProduct
    let displayName: String
    let displayPrice: String
    /// The price in the storefront's currency, for comparing packs. 0 when unknown.
    var price: Decimal = 0

    var id: String { product.rawValue }
}

enum PurchaseOutcome: Equatable, Sendable {
    case starsGranted(Int)
    /// A refunded Star pack: the unused Stars that were taken back.
    case starsRevoked(Int)
    case lifetimeUnlocked
    case pending
    case cancelled
}

enum PurchaseError: LocalizedError, Equatable {
    case productUnavailable
    case unverified

    var errorDescription: String? {
        switch self {
        case .productUnavailable:
            return String(localized: "This purchase is not available right now.")
        case .unverified:
            return String(localized: "The purchase could not be verified.")
        }
    }
}

protocol PurchaseServing: Sendable {
    func loadProducts() async -> [StoreProductInfo]
    func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome
    /// Re-reads the App Store's entitlements. Returns whether the lifetime unlock is owned.
    func restorePurchases() async throws -> Bool
    /// Starts listening for transactions that arrive outside a purchase call (Ask to Buy, refunds).
    func startObservingTransactions() async
}

/// Applies one verified transaction to local state. Split from StoreKit so it can be tested.
struct PurchaseFulfillment: Sendable {
    let walletStore: StarWalletManaging & Sendable
    let unlockStore: LifetimeUnlockStoring

    func fulfill(
        product: StoreProduct,
        transactionID: UInt64,
        isRevoked: Bool
    ) async throws -> PurchaseOutcome {
        if product == .lifetimeUnlock {
            unlockStore.setUnlocked(!isRevoked)
            return isRevoked ? .cancelled : .lifetimeUnlocked
        }
        // Refund policy: Apple refunds the payment; the app takes back only the pack's
        // Stars that are still unused. Spent Stars stay spent and the balance never goes negative.
        guard !isRevoked else {
            let removed = try await walletStore.revokePurchase(transactionID: transactionID)
            return .starsRevoked(removed)
        }
        // The wallet checks and records the transaction in the same save, so a redelivery
        // after a crash, or two deliveries at once, credit it only once.
        let count = try await walletStore.creditPurchase(product: product, transactionID: transactionID)
        return .starsGranted(count)
    }
}

actor StoreKitPurchaseService: PurchaseServing {
    private let fulfillment: PurchaseFulfillment
    private var productsByID: [String: Product] = [:]
    private var updatesTask: Task<Void, Never>?
    /// Bumped whenever a lifetime transaction is handled, so a launch scan that started earlier
    /// can't overwrite a purchase that finished while it ran.
    private var lifetimeChangeCount = 0

    init(fulfillment: PurchaseFulfillment) {
        self.fulfillment = fulfillment
    }

    func loadProducts() async -> [StoreProductInfo] {
        do {
            let products = try await Product.products(for: StoreProduct.allCases.map(\.rawValue))
            productsByID = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
        } catch {
            AppLogger.error(
                "Store products failed to load",
                category: .app,
                metadata: ["error": error.localizedDescription]
            )
        }
        return StoreProduct.allCases.compactMap { item in
            guard let product = productsByID[item.rawValue] else { return nil }
            return StoreProductInfo(
                product: item,
                displayName: product.displayName,
                displayPrice: product.displayPrice,
                price: product.price
            )
        }
    }

    func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome {
        if productsByID[product.rawValue] == nil {
            _ = await loadProducts()
        }
        guard let storeProduct = productsByID[product.rawValue] else {
            throw PurchaseError.productUnavailable
        }
        switch try await storeProduct.purchase() {
        case .success(let verification):
            return try await handle(verification)
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    func restorePurchases() async throws -> Bool {
        try await AppStore.sync()
        return await refreshLifetimeEntitlement()
    }

    func startObservingTransactions() async {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                await self?.handleUpdate(update)
            }
        }
        _ = await refreshLifetimeEntitlement()
        await applyRefundsMissedWhileClosed()
    }

    /// `Transaction.currentEntitlements` never lists consumables, and `Transaction.updates` is not
    /// guaranteed to replay a refund that happened while the app was closed. So each launch also
    /// reads the full history and takes back the unused Stars of every refunded Star pack. The
    /// wallet records revoked ids, so running this again changes nothing.
    private func applyRefundsMissedWhileClosed() async {
        var removedTotal = 0
        var refundedPacks = 0
        for await result in Transaction.all {
            guard case .verified(let transaction) = result,
                  transaction.revocationDate != nil,
                  let product = StoreProduct(rawValue: transaction.productID),
                  product.baseStarCount > 0 else { continue }
            refundedPacks += 1
            do {
                if case .starsRevoked(let removed) = try await fulfillment.fulfill(
                    product: product,
                    transactionID: transaction.id,
                    isRevoked: true
                ) {
                    removedTotal += removed
                }
            } catch {
                AppLogger.error(
                    "Refund scan could not apply a revoked pack",
                    category: .app,
                    metadata: ["error": error.localizedDescription]
                )
            }
        }
        if refundedPacks > 0 {
            ProductAnalytics.purchaseEvent("refund_scan", attributes: [
                "refunded_packs": refundedPacks,
                "stars_removed": removedTotal
            ])
        }
        if removedTotal > 0 {
            await MainActor.run {
                NotificationCenter.default.post(name: .purchasesDidChange, object: nil)
            }
        }
    }

    private func handleUpdate(_ update: VerificationResult<Transaction>) async {
        do {
            _ = try await handle(update)
            await MainActor.run {
                NotificationCenter.default.post(name: .purchasesDidChange, object: nil)
            }
        } catch {
            AppLogger.error(
                "Store transaction update could not be applied",
                category: .app,
                metadata: ["error": error.localizedDescription]
            )
        }
    }

    /// The cached flag follows the App Store: a refund or a sign-out clears it on the next launch.
    private func refreshLifetimeEntitlement() async -> Bool {
        let changeCountAtStart = lifetimeChangeCount
        var owned = false
        for await entitlement in Transaction.currentEntitlements {
            if case .verified(let transaction) = entitlement,
               transaction.productID == StoreProduct.lifetimeUnlock.rawValue,
               transaction.revocationDate == nil {
                owned = true
            }
        }
        // A purchase, refund or revocation that landed during the scan is newer than the scan itself
        // (even when the scan saw the old "owned" state), so it wins in both directions.
        let cachedBefore = fulfillment.unlockStore.isUnlocked
        let applied = lifetimeChangeCount == changeCountAtStart
        if applied {
            fulfillment.unlockStore.setUnlocked(owned)
        }
        ProductAnalytics.purchaseEvent("entitlement_checked", attributes: [
            "store_owned": owned,
            "cached_before": cachedBefore,
            "applied": applied,
            "cached_after": fulfillment.unlockStore.isUnlocked
        ])
        return fulfillment.unlockStore.isUnlocked
    }

    private func handle(_ verification: VerificationResult<Transaction>) async throws -> PurchaseOutcome {
        guard case .verified(let transaction) = verification else {
            throw PurchaseError.unverified
        }
        guard let product = StoreProduct(rawValue: transaction.productID) else {
            await transaction.finish()
            return .cancelled
        }
        if product == .lifetimeUnlock {
            lifetimeChangeCount += 1
        }
        ProductAnalytics.purchaseEvent("transaction_received", attributes: [
            "pack_tier": product.analyticsPackTier,
            "revoked": transaction.revocationDate != nil
        ])
        // Finish only after the grant is persisted; an unfinished transaction is redelivered.
        let outcome = try await fulfillment.fulfill(
            product: product,
            transactionID: transaction.id,
            isRevoked: transaction.revocationDate != nil
        )
        await transaction.finish()
        return outcome
    }
}

actor FakePurchaseService: PurchaseServing {
    private let fulfillment: PurchaseFulfillment
    private var nextTransactionID: UInt64 = 1

    init(fulfillment: PurchaseFulfillment) {
        self.fulfillment = fulfillment
    }

    func loadProducts() async -> [StoreProductInfo] {
        StoreProduct.allCases.map {
            StoreProductInfo(
                product: $0,
                displayName: $0.rawValue,
                displayPrice: Self.listPrice($0),
                price: Self.listAmount($0)
            )
        }
    }

    /// The App Store Connect list price, so fake-store screenshots match the real store.
    static func listPrice(_ product: StoreProduct) -> String {
        switch product {
        case .stars30: return "$0.99"
        case .stars120: return "$2.99"
        case .stars300: return "$4.99"
        case .lifetimeUnlock: return "$9.99"
        }
    }

    static func listAmount(_ product: StoreProduct) -> Decimal {
        switch product {
        case .stars30: return Decimal(string: "0.99")!
        case .stars120: return Decimal(string: "2.99")!
        case .stars300: return Decimal(string: "4.99")!
        case .lifetimeUnlock: return Decimal(string: "9.99")!
        }
    }

    func purchase(_ product: StoreProduct) async throws -> PurchaseOutcome {
        defer { nextTransactionID += 1 }
        return try await fulfillment.fulfill(
            product: product,
            transactionID: nextTransactionID,
            isRevoked: false
        )
    }

    func restorePurchases() async throws -> Bool {
        fulfillment.unlockStore.isUnlocked
    }

    func startObservingTransactions() async {}

}
