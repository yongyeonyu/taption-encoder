import Foundation
import StoreKit

/// The three in-app purchases. Identifiers must match App Store Connect and `Products.storekit`.
enum StoreProduct: String, CaseIterable, Sendable {
    case stars20 = "com.taption.encoder.stars.20"
    case stars100 = "com.taption.encoder.stars.100"
    case lifetimeUnlock = "com.taption.encoder.unlock.lifetime"

    /// Stars a single purchase adds to the wallet. The lifetime unlock adds none: it removes the need.
    var baseStarCount: Int {
        switch self {
        case .stars20: return 20
        case .stars100: return 100
        case .lifetimeUnlock: return 0
        }
    }
}

enum PurchaseGrantPolicy {
    /// Extra Stars on the very first Star purchase, to lower the first-payment hurdle.
    static let firstPurchaseBonus = 10

    /// Only the 20-pack carries the bonus, so the 100-pack stays the better per-Star price.
    static func starsToGrant(for product: StoreProduct, totalPurchasedBefore: Int) -> Int {
        guard product.baseStarCount > 0 else { return 0 }
        let isFirstStarPurchase = totalPurchasedBefore <= 0
        let bonus = (product == .stars20 && isFirstStarPurchase) ? firstPurchaseBonus : 0
        return product.baseStarCount + bonus
    }
}

/// Whether the lifetime unlock is owned. Read synchronously by ad code and the encoding start path,
/// so it is a cached flag; StoreKit's current entitlements are the source of truth and overwrite it.
protocol LifetimeUnlockStoring: Sendable {
    var isUnlocked: Bool { get }
    func setUnlocked(_ unlocked: Bool)
}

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
    nonisolated(unsafe) static var store: LifetimeUnlockStoring = UserDefaultsLifetimeUnlockStore.shared

    static var isActive: Bool {
        store.isUnlocked
    }
}

/// Consumable transactions already credited, so a redelivered transaction never grants twice.
protocol ProcessedTransactionStoring: Sendable {
    func contains(_ transactionID: UInt64) -> Bool
    func insert(_ transactionID: UInt64)
}

struct UserDefaultsProcessedTransactionStore: ProcessedTransactionStoring, @unchecked Sendable {
    static let key = "com.taption.encoder.purchases.processedTransactionIDs"
    private static let limit = 500

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func contains(_ transactionID: UInt64) -> Bool {
        stored.contains(String(transactionID))
    }

    func insert(_ transactionID: UInt64) {
        var ids = stored
        guard !ids.contains(String(transactionID)) else { return }
        ids.append(String(transactionID))
        defaults.set(Array(ids.suffix(Self.limit)), forKey: Self.key)
    }

    private var stored: [String] {
        defaults.stringArray(forKey: Self.key) ?? []
    }
}

struct StoreProductInfo: Identifiable, Equatable, Sendable {
    let product: StoreProduct
    let displayName: String
    let displayPrice: String

    var id: String { product.rawValue }
}

enum PurchaseOutcome: Equatable, Sendable {
    case starsGranted(Int)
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
            return "This purchase is not available right now."
        case .unverified:
            return "The purchase could not be verified."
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
    let processedStore: ProcessedTransactionStoring

    func fulfill(
        product: StoreProduct,
        transactionID: UInt64,
        isRevoked: Bool
    ) async throws -> PurchaseOutcome {
        if product == .lifetimeUnlock {
            unlockStore.setUnlocked(!isRevoked)
            return isRevoked ? .cancelled : .lifetimeUnlocked
        }
        guard !isRevoked, !processedStore.contains(transactionID) else {
            return .starsGranted(0)
        }
        let before = await walletStore.currentSnapshot()
        let count = PurchaseGrantPolicy.starsToGrant(
            for: product,
            totalPurchasedBefore: before.totalPurchased
        )
        _ = try await walletStore.purchaseStars(count: count, source: product.rawValue)
        processedStore.insert(transactionID)
        return .starsGranted(count)
    }
}

actor StoreKitPurchaseService: PurchaseServing {
    private let fulfillment: PurchaseFulfillment
    private var productsByID: [String: Product] = [:]
    private var updatesTask: Task<Void, Never>?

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
                displayPrice: product.displayPrice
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
                _ = try? await self?.handle(update)
            }
        }
        _ = await refreshLifetimeEntitlement()
    }

    /// The cached flag follows the App Store: a refund or a sign-out clears it on the next launch.
    private func refreshLifetimeEntitlement() async -> Bool {
        var owned = false
        for await entitlement in Transaction.currentEntitlements {
            if case .verified(let transaction) = entitlement,
               transaction.productID == StoreProduct.lifetimeUnlock.rawValue,
               transaction.revocationDate == nil {
                owned = true
            }
        }
        fulfillment.unlockStore.setUnlocked(owned)
        return owned
    }

    private func handle(_ verification: VerificationResult<Transaction>) async throws -> PurchaseOutcome {
        guard case .verified(let transaction) = verification else {
            throw PurchaseError.unverified
        }
        guard let product = StoreProduct(rawValue: transaction.productID) else {
            await transaction.finish()
            return .cancelled
        }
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
            StoreProductInfo(product: $0, displayName: $0.rawValue, displayPrice: "$0.00")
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
