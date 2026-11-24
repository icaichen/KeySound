import Foundation
import StoreKit

/// Manages Mac App Store In-App Purchases using StoreKit 2.
/// Product IDs must match the In-App Purchases configured in App Store Connect:
/// - `com.keysound.pro` (Non-Consumable: KeySound Pro Pass, +15 AI Sound Credits)
/// - `com.keysound.credits.20` (Consumable: +20 AI Sound Credits)
@MainActor
final class StoreKitManager: ObservableObject {
    static let shared = StoreKitManager()

    static let proProductID = "com.keysound.pro"
    static let topUpProductID = "com.keysound.credits.20"
    static let allProductIDs: [String] = [proProductID, topUpProductID]

    @Published private(set) var products: [Product] = []
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var purchasingProductID: String?
    @Published var statusMessage: String?
    @Published var isError = false

    private var transactionListenerTask: Task<Void, Never>?
    private let processedTransactionsKey = "keysound.processedStoreKitTxIds"

    private init() {
        transactionListenerTask = listenForTransactions()
        Task {
            await loadProducts()
            await syncEntitlementsFromAppStore()
        }
    }

    deinit {
        transactionListenerTask?.cancel()
    }

    var proProduct: Product? {
        products.first { $0.id == Self.proProductID }
    }

    var topUpProduct: Product? {
        products.first { $0.id == Self.topUpProductID }
    }

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }

        do {
            let fetched = try await Product.products(for: Self.allProductIDs)
            self.products = fetched.sorted { $0.price > $1.price }
        } catch {
            statusMessage = "Unable to load App Store products: \(error.localizedDescription)"
            isError = true
        }
    }

    func purchasePro() async {
        await purchase(productID: Self.proProductID)
    }

    func purchaseTopUp() async {
        await purchase(productID: Self.topUpProductID)
    }

    func purchase(productID: String) async {
        if products.isEmpty {
            await loadProducts()
        }
        guard let product = products.first(where: { $0.id == productID }) else {
            statusMessage = "App Store product (\(productID)) is not available yet. Please try again later."
            isError = true
            return
        }

        purchasingProductID = productID
        statusMessage = nil
        isError = false
        defer { purchasingProductID = nil }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try verify(verification)
                await handleVerifiedTransaction(transaction)
                await transaction.finish()
            case .userCancelled:
                break
            case .pending:
                statusMessage = "Purchase is pending approval."
                isError = false
            @unknown default:
                statusMessage = "Unknown purchase state."
                isError = true
            }
        } catch {
            statusMessage = "Purchase failed: \(error.localizedDescription)"
            isError = true
        }
    }

    func restorePurchases() async {
        statusMessage = nil
        isError = false
        do {
            try await AppStore.sync()
            await syncEntitlementsFromAppStore()
            if ProManager.shared.isPro {
                statusMessage = "Purchases restored. KeySound Pro is active."
                isError = false
            } else {
                statusMessage = "No previous Pro purchase found for this Apple ID."
                isError = false
            }
        } catch {
            statusMessage = "Restore failed: \(error.localizedDescription)"
            isError = true
        }
    }

    private func syncEntitlementsFromAppStore() async {
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               transaction.productID == Self.proProductID,
               transaction.revocationDate == nil {
                await handleVerifiedTransaction(transaction, isRestore: true)
            }
        }
    }

    private func listenForTransactions() -> Task<Void, Never> {
        Task.detached { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                do {
                    let transaction = try await self.verify(result)
                    await self.handleVerifiedTransaction(transaction)
                    await transaction.finish()
                } catch {
                    await MainActor.run {
                        self.statusMessage = "Transaction verification failed: \(error.localizedDescription)"
                        self.isError = true
                    }
                }
            }
        }
    }

    private func verify<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let safe):
            return safe
        case .unverified(_, let error):
            throw error
        }
    }

    private func handleVerifiedTransaction(_ transaction: Transaction, isRestore: Bool = false) async {
        guard transaction.revocationDate == nil else { return }

        let txID = String(transaction.id)
        var processed = Set(UserDefaults.standard.stringArray(forKey: processedTransactionsKey) ?? [])
        let alreadyProcessed = processed.contains(txID)

        if transaction.productID == Self.proProductID {
            ProManager.shared.isPro = true
            if !alreadyProcessed {
                let credits = isRestore ? 0 : 15
                if credits > 0 {
                    await ProManager.shared.syncStoreKitPurchase(
                        transactionID: txID,
                        productID: transaction.productID,
                        plan: "pro",
                        creditsToGrant: credits
                    )
                }
                processed.insert(txID)
                UserDefaults.standard.set(Array(processed), forKey: processedTransactionsKey)
                if !isRestore {
                    statusMessage = "KeySound Pro unlocked! Added 15 AI Sound Credits."
                    isError = false
                }
            }
        } else if transaction.productID == Self.topUpProductID, !alreadyProcessed {
            await ProManager.shared.syncStoreKitPurchase(
                transactionID: txID,
                productID: transaction.productID,
                plan: "topup",
                creditsToGrant: 20
            )
            processed.insert(txID)
            UserDefaults.standard.set(Array(processed), forKey: processedTransactionsKey)
            statusMessage = "Top-up applied! Added 20 AI Sound Credits."
            isError = false
        }
    }
}
