import Combine
import SwiftUI

/// Drop-in for SwiftUI's `@State`. The Command Line Tools toolchain can't load
/// SwiftUI's macro plugin, so `@State` won't compile without full Xcode;
/// `@StateObject` isn't a macro and gives the same lifetime.
@propertyWrapper
struct LocalState<Value>: DynamicProperty {
    private final class Box: ObservableObject {
        @Published var value: Value
        init(_ value: Value) { self.value = value }
    }

    @StateObject private var box: Box

    init(wrappedValue: Value) {
        _box = StateObject(wrappedValue: Box(wrappedValue))
    }

    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { box.value }, set: { box.value = $0 })
    }
}
