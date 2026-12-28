import Foundation
import SwiftData

extension ModelContext {
    /// Saves, and reports a save that fails. The change stays in this context,
    /// so the app carries on with it and the next save tries again; what is at
    /// risk is losing it when the app closes.
    func saveOrReport(function: String = #function) {
        do { try save() } catch {
            ClientEventLogger.log("store.save.failed", detail: [
                "from": .string(function), "error": ClientEventLogger.describe(error)
            ], cause: error)
        }
    }
}
