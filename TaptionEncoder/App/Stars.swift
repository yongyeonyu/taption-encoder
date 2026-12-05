import CryptoKit
import Foundation
import Security

enum StarLedgerEventKind: String, Codable, Equatable {
    case initialInstallBonus
    case rewardEarned
    case encodingStart
    case failureRefund
    case purchase
    /// Stars taken back after the App Store refunded a pack. Only the unused part is removed.
    case purchaseRefund
}

struct StarLedgerEvent: Identifiable, Codable, Equatable {
    var id: UUID
    var kind: StarLedgerEventKind
    var delta: Int
    var note: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        kind: StarLedgerEventKind,
        delta: Int,
        note: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.delta = delta
        self.note = note
        self.createdAt = createdAt
    }
}

struct StarWalletSnapshot: Codable, Equatable {
    var balance: Int
    var totalEarned: Int
    var totalSpent: Int
    var totalPurchased: Int
    var sequence: Int64
    var lastUpdatedAt: Date
    var events: [StarLedgerEvent]
    /// App Store transactions already credited. Written in the same save as the Stars they added,
    /// so a redelivered or concurrent transaction can never be credited twice.
    var creditedTransactionIDs: [UInt64] = []
    /// Unused Stars left from each purchase, keyed by transaction id, so a refund knows what it may
    /// take back. Spending reduces the oldest pack first; used-up packs are removed.
    var purchaseGrants: [String: Int] = [:]
    /// Refunds already applied, so a redelivered revocation takes Stars back only once.
    var revokedTransactionIDs: [UInt64] = []
    /// The pack each recently spent Star came from, newest last, "" for a Star that was not bought. A failure
    /// refund puts the Star back into that pack.
    var spentStarPacks: [String] = []

    static let creditedTransactionLimit = 2_000
    static let spentStarHistoryLimit = 20

    private enum CodingKeys: String, CodingKey {
        case balance, totalEarned, totalSpent, totalPurchased, sequence, lastUpdatedAt, events
        case creditedTransactionIDs, purchaseGrants, revokedTransactionIDs, spentStarPacks
    }

    static let empty = StarWalletSnapshot(
        balance: 0,
        totalEarned: 0,
        totalSpent: 0,
        totalPurchased: 0,
        sequence: 0,
        lastUpdatedAt: Date(timeIntervalSince1970: 0),
        events: []
    )

    var badgeText: String {
        if balance > 999 {
            return "999+"
        }
        return String(format: "%03d", max(balance, 0))
    }
}

extension StarWalletSnapshot {
    /// Wallets saved before purchases existed have no `creditedTransactionIDs`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        balance = try container.decode(Int.self, forKey: .balance)
        totalEarned = try container.decode(Int.self, forKey: .totalEarned)
        totalSpent = try container.decode(Int.self, forKey: .totalSpent)
        totalPurchased = try container.decode(Int.self, forKey: .totalPurchased)
        sequence = try container.decode(Int64.self, forKey: .sequence)
        lastUpdatedAt = try container.decode(Date.self, forKey: .lastUpdatedAt)
        events = try container.decode([StarLedgerEvent].self, forKey: .events)
        creditedTransactionIDs = try container.decodeIfPresent([UInt64].self, forKey: .creditedTransactionIDs) ?? []
        purchaseGrants = try container.decodeIfPresent([String: Int].self, forKey: .purchaseGrants) ?? [:]
        revokedTransactionIDs = try container.decodeIfPresent([UInt64].self, forKey: .revokedTransactionIDs) ?? []
        spentStarPacks = try container.decodeIfPresent([String].self, forKey: .spentStarPacks) ?? []
    }

    /// Applies one purchase unless its transaction was already credited. Returns the Stars added.
    mutating func creditPurchase(product: StoreProduct, transactionID: UInt64, at now: Date) -> Int {
        guard !creditedTransactionIDs.contains(transactionID) else {
            return 0
        }
        // A refund seen before the credit (a launch scan on a fresh install) must not be undone by it.
        guard !revokedTransactionIDs.contains(transactionID) else {
            return 0
        }
        let count = PurchaseGrantPolicy.starsToGrant(for: product, totalPurchasedBefore: totalPurchased)
        creditedTransactionIDs.append(transactionID)
        creditedTransactionIDs = Array(creditedTransactionIDs.suffix(Self.creditedTransactionLimit))
        guard count > 0 else {
            return 0
        }
        balance += count
        totalPurchased += count
        purchaseGrants[String(transactionID)] = count
        sequence += 1
        lastUpdatedAt = now
        events.append(StarLedgerEvent(kind: .purchase, delta: count, note: product.rawValue, createdAt: now))
        events = Array(events.suffix(120))
        return count
    }

    /// Spending uses bought Stars first, oldest purchase first, and records what each pack has
    /// left in `purchaseGrants`. A refund can then take back exactly that pack's unused Stars and
    /// never Stars from a later pack or from ads. Packs used up are dropped, so the map stays small.
    mutating func consumePurchasedStars(_ count: Int) {
        var remaining = count
        let oldestFirst = purchaseGrants.keys.sorted { (UInt64($0) ?? 0) < (UInt64($1) ?? 0) }
        for key in oldestFirst where remaining > 0 {
            let left = purchaseGrants[key] ?? 0
            let used = min(left, remaining)
            remaining -= used
            purchaseGrants[key] = left - used > 0 ? left - used : nil
            spentStarPacks.append(contentsOf: repeatElement(key, count: max(used, 0)))
        }
        spentStarPacks.append(contentsOf: repeatElement("", count: max(remaining, 0)))
        spentStarPacks = Array(spentStarPacks.suffix(Self.spentStarHistoryLimit))
    }

    /// Returns the most recently spent Star to the pack it came from, unless that pack has been refunded since.
    mutating func restoreSpentStarToItsPack() {
        guard let key = spentStarPacks.popLast(),
              let transactionID = UInt64(key),
              !revokedTransactionIDs.contains(transactionID) else {
            return
        }
        purchaseGrants[key, default: 0] += 1
    }

    /// Applies an App Store refund of a Star pack: takes back only what is still unused,
    /// so the balance never goes below zero. Returns the Stars removed (0 if already applied).
    mutating func revokePurchase(transactionID: UInt64, at now: Date) -> Int {
        guard !revokedTransactionIDs.contains(transactionID) else {
            return 0
        }
        revokedTransactionIDs.append(transactionID)
        revokedTransactionIDs = Array(revokedTransactionIDs.suffix(Self.creditedTransactionLimit))
        let unused = purchaseGrants.removeValue(forKey: String(transactionID)) ?? 0
        let removed = min(unused, max(balance, 0))
        guard removed > 0 else {
            return 0
        }
        balance -= removed
        sequence += 1
        lastUpdatedAt = now
        events.append(StarLedgerEvent(kind: .purchaseRefund, delta: -removed, note: "app_store_refund", createdAt: now))
        events = Array(events.suffix(120))
        return removed
    }
}

enum StarWalletError: LocalizedError, Equatable {
    case insufficientStars(required: Int, available: Int)

    var errorDescription: String? {
        switch self {
        case .insufficientStars(let required, let available):
            return String(localized: "Not enough stars. Required \(required), available \(available).")
        }
    }
}

protocol StarWalletManaging {
    func currentSnapshot() async -> StarWalletSnapshot
    func earnStar(source: String) async throws -> StarWalletSnapshot
    func consumeStar(source: String) async throws -> StarWalletSnapshot
    func refundStar(source: String) async throws -> StarWalletSnapshot
    /// Credits one App Store transaction exactly once, first-purchase bonus included.
    /// Counted in `totalPurchased`, not `totalEarned`. Returns the Stars added (0 if already credited).
    func creditPurchase(product: StoreProduct, transactionID: UInt64) async throws -> Int
    /// Applies an App Store refund: removes the refunded pack's Stars that are still unused.
    func revokePurchase(transactionID: UInt64) async throws -> Int
}

protocol StarEarningServing {
    func currentAdState() async -> AdLoadState
    func prepareNextAd() async -> AdLoadState
    func retryNextAdNow() async -> AdLoadState
    func watchAdAndEarnStar() async throws -> StarEarningResult
}

extension StarEarningServing {
    func prepareNextAd() async -> AdLoadState {
        await currentAdState()
    }

    func retryNextAdNow() async -> AdLoadState {
        await prepareNextAd()
    }
}

struct StarEarningResult: Equatable {
    var adResult: RewardedAdShowResult
    var snapshot: StarWalletSnapshot
}

/// The Star taken for the conversion that is running.
struct StarChargeRecord: Codable, Equatable {
    var planID: UUID
    var sourceName: String
}

/// A Star the user is owed and has not received yet.
struct OwedStarCredit: Codable, Equatable {
    enum Kind: String, Codable { case refund, adReward }
    var id = UUID()
    var kind: Kind
    var source: String
}

/// What must outlive the process about Stars in flight: the charge of the running conversion, so a crash or a
/// system stop is refunded on the next launch, and the Stars owed after writes that failed.
protocol StarChargeJournaling: AnyObject {
    var activeCharge: StarChargeRecord? { get set }
    var owedCredits: [OwedStarCredit] { get set }
}

final class InMemoryStarChargeJournal: StarChargeJournaling {
    var activeCharge: StarChargeRecord?
    var owedCredits: [OwedStarCredit] = []
}

final class UserDefaultsStarChargeJournal: StarChargeJournaling {
    private let defaults: UserDefaults
    private let chargeKey = "com.taption.encoder.stars.activeCharge"
    private let owedKey = "com.taption.encoder.stars.owedCredits"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var activeCharge: StarChargeRecord? {
        get { read(StarChargeRecord.self, key: chargeKey) }
        set { write(newValue, key: chargeKey) }
    }

    var owedCredits: [OwedStarCredit] {
        get { read([OwedStarCredit].self, key: owedKey) ?? [] }
        set { write(newValue.isEmpty ? nil : newValue, key: owedKey) }
    }

    private func read<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func write<Value: Encodable>(_ value: Value?, key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }
}

/// The rewarded ad was watched to the end, but the Star could not be written.
struct StarEarningRewardNotSaved: Error {
    static let source = "rewarded_ad"
    var underlying: Error
}

/// A Star the user is owed is written again when the write fails. A failed write changes nothing
/// (`StarWalletStore` commits with the file), so repeating it cannot add the Star twice.
enum StarCreditRetry {
    static let delays: [Duration] = [.milliseconds(300), .seconds(2)]

    static func run(
        delays: [Duration] = StarCreditRetry.delays,
        _ write: () async throws -> StarWalletSnapshot
    ) async throws -> StarWalletSnapshot {
        var remaining = delays[...]
        while true {
            do {
                return try await write()
            } catch {
                guard let delay = remaining.popFirst() else { throw error }
                // A cancelled caller still owes the Star, so the wait is skipped rather than given up.
                try? await Task.sleep(for: delay)
            }
        }
    }
}

struct DefaultStarEarningService: StarEarningServing {
    var walletStore: any StarWalletManaging
    var rewardedAdProvider: any RewardedAdProviding

    func currentAdState() async -> AdLoadState {
        await rewardedAdProvider.currentRewardedState()
    }

    func prepareNextAd() async -> AdLoadState {
        await rewardedAdProvider.preloadRewardedAd()
    }

    func retryNextAdNow() async -> AdLoadState {
        await rewardedAdProvider.retryRewardedAdNow()
    }

    func watchAdAndEarnStar() async throws -> StarEarningResult {
        let adResult = await rewardedAdProvider.showRewardedAd()
        switch adResult {
        case .earnedReward:
            do {
                let snapshot = try await StarCreditRetry.run {
                    try await walletStore.earnStar(source: StarEarningRewardNotSaved.source)
                }
                return StarEarningResult(adResult: adResult, snapshot: snapshot)
            } catch {
                // The ad was watched to the end. The caller keeps the reward and writes it later.
                throw StarEarningRewardNotSaved(underlying: error)
            }
        case .closedWithoutReward, .unavailable:
            return StarEarningResult(
                adResult: adResult,
                snapshot: await walletStore.currentSnapshot()
            )
        }
    }
}

actor FakeStarWalletStore: StarWalletManaging {
    private var snapshot: StarWalletSnapshot
    private let clock: @Sendable () -> Date

    init(
        snapshot: StarWalletSnapshot = .empty,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.snapshot = snapshot
        self.clock = clock
    }

    func currentSnapshot() async -> StarWalletSnapshot {
        snapshot
    }

    func earnStar(source: String) async throws -> StarWalletSnapshot {
        applyEvent(kind: .rewardEarned, delta: 1, note: source)
    }

    func consumeStar(source: String) async throws -> StarWalletSnapshot {
        guard snapshot.balance >= 1 else {
            throw StarWalletError.insufficientStars(required: 1, available: snapshot.balance)
        }
        return applyEvent(kind: .encodingStart, delta: -1, note: source)
    }

    func refundStar(source: String) async throws -> StarWalletSnapshot {
        applyEvent(kind: .failureRefund, delta: 1, note: source)
    }

    func creditPurchase(product: StoreProduct, transactionID: UInt64) async throws -> Int {
        snapshot.creditPurchase(product: product, transactionID: transactionID, at: clock())
    }

    func revokePurchase(transactionID: UInt64) async throws -> Int {
        snapshot.revokePurchase(transactionID: transactionID, at: clock())
    }

    @discardableResult
    private func applyEvent(
        kind: StarLedgerEventKind,
        delta: Int,
        note: String
    ) -> StarWalletSnapshot {
        let now = clock()
        let event = StarLedgerEvent(
            kind: kind,
            delta: delta,
            note: note,
            createdAt: now
        )
        if kind == .failureRefund {
            snapshot.restoreSpentStarToItsPack()
        }
        snapshot.balance = max(snapshot.balance + delta, 0)
        snapshot.sequence += 1
        snapshot.lastUpdatedAt = now
        snapshot.events.append(event)
        snapshot.events = Array(snapshot.events.suffix(120))
        if kind == .purchase {
            snapshot.totalPurchased += delta
        } else if delta > 0 {
            snapshot.totalEarned += delta
        } else if delta < 0 {
            snapshot.totalSpent += abs(delta)
            snapshot.consumePurchasedStars(abs(delta))
        }
        return snapshot
    }
}

protocol StarWalletSecureStoring: Sendable {
    func loadOrCreateEncryptionKeyData() throws -> Data
    func loadIntegrityMetadata() throws -> StarWalletIntegrityMetadata?
    func saveIntegrityMetadata(_ metadata: StarWalletIntegrityMetadata) throws
    func clearIntegrityMetadata() throws
    func loadLastWalletSnapshot() throws -> StarWalletSnapshot?
    func saveLastWalletSnapshot(_ snapshot: StarWalletSnapshot) throws
    func loadInitialBonusGranted() throws -> Bool
    func saveInitialBonusGranted() throws
}

struct StarWalletIntegrityMetadata: Codable, Equatable, Sendable {
    var sequence: Int64
    var digest: Data
}

struct KeychainStarWalletSecureStore: StarWalletSecureStoring {
    private let service: String
    private let encryptionKeyAccount = "wallet-encryption-key"
    private let integrityAccount = "wallet-integrity-metadata"
    private let lastWalletSnapshotAccount = "last-wallet-snapshot"
    private let initialBonusGrantedAccount = "initial-bonus-granted"

    init(service: String = "\(Bundle.main.bundleIdentifier ?? "com.taption.encoder").stars") {
        self.service = service
    }

    func loadOrCreateEncryptionKeyData() throws -> Data {
        if let existing = try load(account: encryptionKeyAccount) {
            return existing
        }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        try saveOrUpdate(data: data, account: encryptionKeyAccount)
        return data
    }

    func loadIntegrityMetadata() throws -> StarWalletIntegrityMetadata? {
        guard let data = try load(account: integrityAccount) else {
            return nil
        }
        return try JSONDecoder.starWalletDecoder.decode(StarWalletIntegrityMetadata.self, from: data)
    }

    func saveIntegrityMetadata(_ metadata: StarWalletIntegrityMetadata) throws {
        let data = try JSONEncoder.starWalletEncoder.encode(metadata)
        try saveOrUpdate(data: data, account: integrityAccount)
    }

    func clearIntegrityMetadata() throws {
        try delete(account: integrityAccount)
    }

    func loadLastWalletSnapshot() throws -> StarWalletSnapshot? {
        guard let data = try load(account: lastWalletSnapshotAccount) else {
            return nil
        }
        return try JSONDecoder.starWalletDecoder.decode(StarWalletSnapshot.self, from: data)
    }

    func saveLastWalletSnapshot(_ snapshot: StarWalletSnapshot) throws {
        let data = try JSONEncoder.starWalletEncoder.encode(snapshot)
        try saveOrUpdate(data: data, account: lastWalletSnapshotAccount)
    }

    func loadInitialBonusGranted() throws -> Bool {
        guard let data = try load(account: initialBonusGrantedAccount) else {
            return false
        }
        return String(data: data, encoding: .utf8) == "1"
    }

    func saveInitialBonusGranted() throws {
        try saveOrUpdate(data: Data("1".utf8), account: initialBonusGrantedAccount)
    }

    private func load(account: String) throws -> Data? {
        let query = baseQuery(account: account).merging(
            [
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
        ) { _, new in new }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            return item as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw keychainError(status: status)
        }
    }

    private func saveOrUpdate(data: Data, account: String) throws {
        let query = baseQuery(account: account)
        // Readable after the first unlock, so a refund during a locked background encode can be saved.
        // Updating an older item also moves it to this class.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var insertQuery = query
            insertQuery[kSecValueData as String] = data
            insertQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let insertStatus = SecItemAdd(insertQuery as CFDictionary, nil)
            guard insertStatus == errSecSuccess else {
                throw keychainError(status: insertStatus)
            }
        default:
            throw keychainError(status: status)
        }
    }

    private func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw keychainError(status: status)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        #if os(macOS)
        // The Mac app must use the data protection keychain, as iOS always does. The legacy file keychain asks
        // the user for the login password when an item's owner signature differs (another build, an update),
        // and the read then blocks until someone answers.
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private func keychainError(status: OSStatus) -> NSError {
        NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error"]
        )
    }
}

actor StarWalletStore: StarWalletManaging {
    static let initialInstallBonusStarCount = 3

    private let fileURL: URL
    private let quarantineDirectoryURL: URL
    private let secureStore: any StarWalletSecureStoring
    private let fileManager: FileManager
    private let clock: @Sendable () -> Date
    private var cachedSnapshot: StarWalletSnapshot?

    init(
        fileURL: URL = TaptionEncoderStorageLocations.starWalletFileURL,
        quarantineDirectoryURL: URL = TaptionEncoderStorageLocations.starWalletQuarantineDirectoryURL,
        secureStore: any StarWalletSecureStoring = KeychainStarWalletSecureStore(),
        fileManager: FileManager = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.quarantineDirectoryURL = quarantineDirectoryURL
        self.secureStore = secureStore
        self.fileManager = fileManager
        self.clock = clock
    }

    /// An unreadable Keychain (device locked) must not look like an empty wallet: it falls back to the
    /// last wallet this process read or wrote. Only a process that never read the wallet gets `.empty`.
    func currentSnapshot() async -> StarWalletSnapshot {
        do {
            return try loadedSnapshot()
        } catch {
            AppLogger.error(
                "Stars wallet unreadable, using the last known balance",
                category: .app,
                metadata: ["hasCachedSnapshot": "\(cachedSnapshot != nil)"]
            )
            return cachedSnapshot ?? .empty
        }
    }

    /// The wallet to change. A Keychain that can't be read (device locked) throws instead of
    /// handing back an empty wallet, so a change can never overwrite paid Stars with zero.
    private func loadedSnapshot() throws -> StarWalletSnapshot {
        if let cachedSnapshot {
            return cachedSnapshot
        }
        do {
            let snapshot = try loadSnapshot()
            cachedSnapshot = snapshot
            return snapshot
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain {
            AppLogger.warning(
                "Stars wallet unavailable because the Keychain could not be read",
                category: .app,
                metadata: ["status": "\(error.code)"]
            )
            throw error
        } catch {
            return handleIntegrityFailure(reason: "load_failed", error: error)
        }
    }

    func earnStar(source: String) async throws -> StarWalletSnapshot {
        try await mutate(kind: .rewardEarned, delta: 1, note: source)
    }

    func consumeStar(source: String) async throws -> StarWalletSnapshot {
        let snapshot = try loadedSnapshot()
        guard snapshot.balance >= 1 else {
            throw StarWalletError.insufficientStars(required: 1, available: snapshot.balance)
        }
        return try await mutate(kind: .encodingStart, delta: -1, note: source)
    }

    func refundStar(source: String) async throws -> StarWalletSnapshot {
        try await mutate(kind: .failureRefund, delta: 1, note: source)
    }

    func creditPurchase(product: StoreProduct, transactionID: UInt64) async throws -> Int {
        var snapshot = try loadedSnapshot()
        let count = snapshot.creditPurchase(product: product, transactionID: transactionID, at: clock())
        try persist(snapshot)
        cachedSnapshot = snapshot
        return count
    }

    func revokePurchase(transactionID: UInt64) async throws -> Int {
        var snapshot = try loadedSnapshot()
        let removed = snapshot.revokePurchase(transactionID: transactionID, at: clock())
        try persist(snapshot)
        cachedSnapshot = snapshot
        return removed
    }

    private func mutate(
        kind: StarLedgerEventKind,
        delta: Int,
        note: String,
    ) async throws -> StarWalletSnapshot {
        var snapshot = try loadedSnapshot()
        let now = clock()
        snapshot.sequence += 1
        snapshot.lastUpdatedAt = now
        snapshot.balance = max(snapshot.balance + delta, 0)
        if kind == .failureRefund {
            snapshot.restoreSpentStarToItsPack()
        }
        if delta > 0 {
            snapshot.totalEarned += delta
        } else if delta < 0 {
            snapshot.totalSpent += abs(delta)
            snapshot.consumePurchasedStars(abs(delta))
        }
        snapshot.events.append(
            StarLedgerEvent(
                kind: kind,
                delta: delta,
                note: note,
                createdAt: now
            )
        )
        snapshot.events = Array(snapshot.events.suffix(120))
        try persist(snapshot)
        cachedSnapshot = snapshot
        return snapshot
    }

    private func loadSnapshot() throws -> StarWalletSnapshot {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            if let snapshot = try restoreSnapshotFromSecureStoreIfAvailable() {
                return snapshot
            }
            return try createInitialInstallBonusSnapshotIfNeeded()
        }

        let encryptedData = try Data(contentsOf: fileURL)
        let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
        let key = SymmetricKey(data: try secureStore.loadOrCreateEncryptionKeyData())
        let decryptedData = try AES.GCM.open(sealedBox, using: key)
        let snapshot = try JSONDecoder.starWalletDecoder.decode(StarWalletSnapshot.self, from: decryptedData)
        try validateIntegrity(snapshot: snapshot, encryptedData: encryptedData)
        try syncIntegrityMetadataIfNeeded(snapshot: snapshot, encryptedData: encryptedData)
        try markInitialBonusGrantedIfNeeded()
        try secureStore.saveLastWalletSnapshot(snapshot)
        return snapshot
    }

    private func restoreSnapshotFromSecureStoreIfAvailable() throws -> StarWalletSnapshot? {
        guard let snapshot = try secureStore.loadLastWalletSnapshot() else {
            return nil
        }
        try persist(snapshot)
        try markInitialBonusGrantedIfNeeded()
        AppLogger.info(
            "Stars wallet restored from Keychain snapshot",
            category: .app,
            metadata: [
                "stars": "\(snapshot.balance)",
                "sequence": "\(snapshot.sequence)"
            ]
        )
        return snapshot
    }

    private func createInitialInstallBonusSnapshotIfNeeded() throws -> StarWalletSnapshot {
        guard try !secureStore.loadInitialBonusGranted() else {
            return .empty
        }

        let now = clock()
        let snapshot = StarWalletSnapshot(
            balance: Self.initialInstallBonusStarCount,
            totalEarned: Self.initialInstallBonusStarCount,
            totalSpent: 0,
            totalPurchased: 0,
            sequence: 1,
            lastUpdatedAt: now,
            events: [
                StarLedgerEvent(
                    kind: .initialInstallBonus,
                    delta: Self.initialInstallBonusStarCount,
                    note: "initial_install_bonus",
                    createdAt: now
                )
            ]
        )
        try persist(snapshot)
        try secureStore.saveInitialBonusGranted()
        AppLogger.info(
            "Initial install Stars bonus granted",
            category: .app,
            metadata: ["stars": "\(Self.initialInstallBonusStarCount)"]
        )
        return snapshot
    }

    private func markInitialBonusGrantedIfNeeded() throws {
        guard try !secureStore.loadInitialBonusGranted() else {
            return
        }
        try secureStore.saveInitialBonusGranted()
    }

    private func persist(_ snapshot: StarWalletSnapshot) throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encodedSnapshot = try JSONEncoder.starWalletEncoder.encode(snapshot)
        let key = SymmetricKey(data: try secureStore.loadOrCreateEncryptionKeyData())
        let sealedBox = try AES.GCM.seal(encodedSnapshot, using: key)
        guard let encryptedData = sealedBox.combined else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "The stars wallet could not be encrypted.")]
            )
        }
        try encryptedData.write(to: fileURL, options: [.atomic])
        // The change is made once the file holds it. Reporting a failure from here on would leave a change on disk
        // that the caller believes never happened, so the Keychain copies are caught up by the next load instead.
        do {
            try syncIntegrityMetadataIfNeeded(snapshot: snapshot, encryptedData: encryptedData, force: true)
        } catch {
            // Metadata left from the previous file could reject this one.
            try? secureStore.clearIntegrityMetadata()
            logMirrorFailure(error)
        }
        do {
            try secureStore.saveLastWalletSnapshot(snapshot)
        } catch {
            logMirrorFailure(error)
        }
    }

    private func logMirrorFailure(_ error: Error) {
        AppLogger.warning(
            "Stars wallet saved, but its Keychain copy was not updated",
            category: .app,
            metadata: ["error": error.localizedDescription]
        )
    }

    private func validateIntegrity(
        snapshot: StarWalletSnapshot,
        encryptedData: Data
    ) throws {
        guard let metadata = try secureStore.loadIntegrityMetadata() else {
            return
        }
        let digest = Self.digest(for: encryptedData)
        if snapshot.sequence < metadata.sequence {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileReadCorruptFile.rawValue,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "The stars wallet appears to have rolled back.")]
            )
        }
        if snapshot.sequence == metadata.sequence,
           digest != metadata.digest {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileReadCorruptFile.rawValue,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "The stars wallet digest did not match the protected metadata.")]
            )
        }
    }

    private func syncIntegrityMetadataIfNeeded(
        snapshot: StarWalletSnapshot,
        encryptedData: Data,
        force: Bool = false
    ) throws {
        let updatedMetadata = StarWalletIntegrityMetadata(
            sequence: snapshot.sequence,
            digest: Self.digest(for: encryptedData)
        )
        if !force,
           let existing = try secureStore.loadIntegrityMetadata(),
           existing == updatedMetadata {
            return
        }
        try secureStore.saveIntegrityMetadata(updatedMetadata)
    }

    /// Falls back to the Keychain copy of the last saved wallet before starting empty,
    /// so a damaged file never wipes purchased Stars or resets the first-purchase bonus.
    private func handleIntegrityFailure(reason: String, error: Error) -> StarWalletSnapshot {
        AppLogger.error(
            "Stars wallet integrity failure",
            category: .app,
            metadata: [
                "reason": reason,
                "error": error.localizedDescription
            ]
        )
        quarantineCorruptedWalletIfNeeded()
        try? secureStore.clearIntegrityMetadata()
        let recovered = (try? secureStore.loadLastWalletSnapshot()) ?? nil
        let snapshot = recovered ?? .empty
        if recovered != nil {
            do {
                try persist(snapshot)
                AppLogger.info(
                    "Stars wallet recovered from the Keychain copy",
                    category: .app,
                    metadata: ["stars": "\(snapshot.balance)", "sequence": "\(snapshot.sequence)"]
                )
            } catch {
                AppLogger.error(
                    "Recovered Stars wallet could not be saved",
                    category: .app,
                    metadata: ["error": error.localizedDescription]
                )
            }
        }
        cachedSnapshot = snapshot
        return snapshot
    }

    private func quarantineCorruptedWalletIfNeeded() {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return
        }
        do {
            try fileManager.createDirectory(
                at: quarantineDirectoryURL,
                withIntermediateDirectories: true
            )
            let quarantinedURL = quarantineDirectoryURL
                .appendingPathComponent("stars-wallet-\(UUID().uuidString).enc", isDirectory: false)
            if fileManager.fileExists(atPath: quarantinedURL.path) {
                try fileManager.removeItem(at: quarantinedURL)
            }
            try fileManager.moveItem(at: fileURL, to: quarantinedURL)
        } catch {
            AppLogger.warning(
                "Stars wallet quarantine failed",
                category: .app,
                metadata: ["error": error.localizedDescription]
            )
            try? fileManager.removeItem(at: fileURL)
        }
    }

    private static func digest(for data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }
}

#if DEBUG
extension StarWalletStore {
    func persistForTesting(_ snapshot: StarWalletSnapshot) throws {
        try persist(snapshot)
    }
}
#endif

extension TaptionEncoderStorageLocations {
    static var starWalletFileURL: URL {
        appSupportDirectoryURL
            .appendingPathComponent("stars-wallet.enc", isDirectory: false)
    }

    static var starWalletQuarantineDirectoryURL: URL {
        appSupportDirectoryURL
            .appendingPathComponent("StarsWalletQuarantine", isDirectory: true)
    }
}

private extension JSONEncoder {
    static let starWalletEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

private extension JSONDecoder {
    static let starWalletDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
