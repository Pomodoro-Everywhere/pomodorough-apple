import Foundation
@testable import Pomodorough

/// Tracks reference-type nodes visited while walking a SwiftUI view tree via
/// `Mirror(reflecting:)` so reference cycles (such as `AppModel` or `NSObject`
/// service/modifier graphs on iOS) cannot cause an infinite loop.
struct ViewMirrorVisited {
    private var visited = Set<ObjectIdentifier>()

    /// Returns `true` when the walker should descend into `value`'s children.
    /// Checks `type(of: value) is AnyClass` before `NSObject` because Swift
    /// value types (`Array`, `String`, etc.) bridge to `NSObject` under
    /// Foundation.
    mutating func shouldDescend(into value: Any) -> Bool {
        guard type(of: value) is AnyClass else {
            return true
        }
        if value is AppModel || value is NSObject {
            return false
        }
        return visited.insert(ObjectIdentifier(value as AnyObject)).inserted
    }
}
