import StoreKit
import StoreKitTest
import XCTest
@testable import Taption_Encoder

/// Runs the real `StoreKitPurchaseService` against `Products.storekit` in a StoreKit test session
/// (no App Store, no sandbox account). Covers buying each pack and Unlimited (buy, restore, refund).
/// A refunded Star pack is not covered here: StoreKitTest does not deliver a consumable's refund to
/// `Transaction.updates`, so that path stays a device check (the wallet side is unit tested).
final class StoreKitPurchaseFlowTests: XCTestCase {
    private final class Unlock: LifetimeUnlockStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isUnlocked: Bool { lock.withLock { value } }
        func setUnlocked(_ unlocked: Bool) { lock.withLock { value = unlocked } }
    }

    private var session: SKTestSession!
    private var wallet: FakeStarWalletStore!
    private var unlock: Unlock!
    private var service: StoreKitPurchaseService!

    override func setUp() async throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TaptionEncoder/Products.storekit")
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        wallet = FakeStarWalletStore()
        unlock = Unlock()
        service = StoreKitPurchaseService(
            fulfillment: PurchaseFulfillment(walletStore: wallet, unlockStore: unlock)
        )
        await service.startObservingTransactions()
    }

    override func tearDown() async throws {
        session.clearTransactions()
        session = nil
    }

    func testStoreListsTheFourProductsWithNewPrices() async {
        let infos = await service.loadProducts()
        let prices = Dictionary(uniqueKeysWithValues: infos.map { ($0.product, $0.displayPrice) })
        XCTAssertEqual(infos.count, 4)
        XCTAssertEqual(prices[.stars30], "$0.99")
        XCTAssertEqual(prices[.stars120], "$2.99")
        XCTAssertEqual(prices[.stars300], "$4.99")
        XCTAssertEqual(prices[.lifetimeUnlock], "$9.99")
    }

    func testEachPackGrantsItsStarsAndFirstPurchaseAddsBonusOnce() async throws {
        let start = await wallet.currentSnapshot().balance
        let first = try await service.purchase(.stars30)
        let second = try await service.purchase(.stars120)
        let third = try await service.purchase(.stars300)
        XCTAssertEqual(first, .starsGranted(40))
        XCTAssertEqual(second, .starsGranted(120))
        XCTAssertEqual(third, .starsGranted(300))
        let end = await wallet.currentSnapshot().balance
        XCTAssertEqual(end - start, 460)
    }

    func testUnlimitedPurchaseAndRefundToggleTheUnlock() async throws {
        let outcome = try await service.purchase(.lifetimeUnlock)
        XCTAssertEqual(outcome, .lifetimeUnlocked)
        XCTAssertTrue(unlock.isUnlocked)

        let restored = try await service.restorePurchases()
        XCTAssertTrue(restored)

        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: UInt(transaction.identifier))
        for _ in 0..<50 where unlock.isUnlocked {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(unlock.isUnlocked)
    }
}
