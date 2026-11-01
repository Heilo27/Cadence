import Foundation

/// A destructive action waiting for the user's yes. Nothing happens on `request`; the item comes
/// back from `confirm()` exactly once, and `cancel()` forgets it. Views drive their confirmation
/// dialogs from this, so "no deletion until confirmed" is a rule with one home.
struct PendingConfirmation<Item> {
    private(set) var item: Item?

    var isPending: Bool { item != nil }

    mutating func request(_ item: Item) { self.item = item }

    /// The confirmed item, or nil if nothing is pending. Clears the request, so it cannot fire twice.
    mutating func confirm() -> Item? {
        defer { item = nil }
        return item
    }

    mutating func cancel() { item = nil }
}
