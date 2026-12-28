// Linux typecheck stand-in for SwiftUI: the subset used by Adapter/TrioPlusCGMManager+UI.swift,
// with SwiftUI's generic shapes (View/body, result builder, bindings), so type errors in that
// file surface on Linux. Not a renderer; nothing here runs.
@_exported import Combine
@_exported import Foundation
import UIKit

// Xcode 16 SDK: the whole protocol is main-actor isolated.
@MainActor @preconcurrency public protocol View { associatedtype Body: View; @ViewBuilder var body: Body { get } }
extension Never: View { public var body: Never { fatalError() } }
public struct EmptyView: View { public init() {}; public var body: Never { fatalError() } }
public struct TupleView<T>: View { public init(_ value: T) {}; public var body: Never { fatalError() } }
public struct ModifiedView<Content>: View { public init() {}; public var body: Never { fatalError() } }
public struct ConditionalView<A: View, B: View>: View { public init() {}; public var body: Never { fatalError() } }
public struct AnyView: View { public init<V: View>(_ v: V) {}; public var body: Never { fatalError() } }

@resultBuilder public enum ViewBuilder {
    public static func buildExpression<V: View>(_ v: V) -> V { v }
    public static func buildBlock() -> EmptyView { EmptyView() }
    public static func buildBlock<V: View>(_ v: V) -> V { v }
    public static func buildBlock<each V: View>(_ v: repeat each V) -> TupleView<(repeat each V)> { TupleView((repeat each v)) }
    public static func buildIf<V: View>(_ v: V?) -> V? { v }
    public static func buildOptional<V: View>(_ v: V?) -> V? { v }
    public static func buildEither<A: View, B: View>(first: A) -> ConditionalView<A, B> { ConditionalView() }
    public static func buildEither<A: View, B: View>(second: B) -> ConditionalView<A, B> { ConditionalView() }
    public static func buildLimitedAvailability<V: View>(_ v: V) -> AnyView { AnyView(v) }
}
extension Optional: View where Wrapped: View { public var body: Never { fatalError() } }

@propertyWrapper @dynamicMemberLookup public struct Binding<Value> {
    public var wrappedValue: Value { get { getter() } nonmutating set { setter(newValue) } }
    private let getter: () -> Value, setter: (Value) -> Void
    public init(get: @escaping () -> Value, set: @escaping (Value) -> Void) { getter = get; setter = set }
    public var projectedValue: Binding<Value> { self }
    public subscript<T>(dynamicMember path: WritableKeyPath<Value, T>) -> Binding<T> {
        Binding<T>(get: { self.wrappedValue[keyPath: path] }, set: { _ in })
    }
}
@propertyWrapper public struct ObservedObject<O: ObservableObject> {
    @dynamicMemberLookup public struct Wrapper {
        let object: O
        public subscript<T>(dynamicMember path: ReferenceWritableKeyPath<O, T>) -> Binding<T> {
            Binding(get: { object[keyPath: path] }, set: { object[keyPath: path] = $0 })
        }
    }
    public var wrappedValue: O
    public init(wrappedValue: O) { self.wrappedValue = wrappedValue }
    public var projectedValue: Wrapper { Wrapper(object: wrappedValue) }
}

public struct Font: Sendable { public static let footnote = Font(), caption = Font(), caption2 = Font(), body = Font() }
public struct Color: Sendable { public static let secondary = Color(), primary = Color(), orange = Color(), red = Color() }
public enum HorizontalAlignment: Sendable { case leading, center, trailing }
public enum TextAlignment: Sendable { case leading, center, trailing }
public struct ButtonRole: Sendable { public static let cancel = ButtonRole(), destructive = ButtonRole() }
public struct TextInputAutocapitalization: Sendable { public static let never = TextInputAutocapitalization(), characters = TextInputAutocapitalization() }

public struct Text: View {
    public init<S: StringProtocol>(_ s: S) {}
    public var body: Never { fatalError() }
}
public struct Image: View { public init(systemName: String) {}; public var body: Never { fatalError() } }
public struct Spacer: View { public init() {}; public var body: Never { fatalError() } }
public struct ProgressView: View { public init() {}; public var body: Never { fatalError() } }
public struct Button<Label: View>: View {
    public init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {}
    public init(role: ButtonRole?, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {}
    public var body: Never { fatalError() }
}
extension Button where Label == Text {
    public init<S: StringProtocol>(_ title: S, action: @escaping () -> Void) {}
    public init<S: StringProtocol>(_ title: S, role: ButtonRole?, action: @escaping () -> Void) {}
}
public struct Toggle: View { public init<S: StringProtocol>(_ title: S, isOn: Binding<Bool>) {}; public var body: Never { fatalError() } }
public struct TextField: View { public init<S: StringProtocol>(_ title: S, text: Binding<String>) {}; public var body: Never { fatalError() } }
public struct SecureField: View { public init<S: StringProtocol>(_ title: S, text: Binding<String>) {}; public var body: Never { fatalError() } }
public struct Form<Content: View>: View { public init(@ViewBuilder content: () -> Content) {}; public var body: Never { fatalError() } }
public struct List<Content: View>: View { public init(@ViewBuilder content: () -> Content) {}; public var body: Never { fatalError() } }
public struct Group<Content: View>: View { public init(@ViewBuilder content: () -> Content) {}; public var body: Never { fatalError() } }
public struct HStack<Content: View>: View { public init(alignment: HorizontalAlignment? = nil, spacing: Double? = nil, @ViewBuilder content: () -> Content) {}; public var body: Never { fatalError() } }
public struct VStack<Content: View>: View { public init(alignment: HorizontalAlignment = .center, spacing: Double? = nil, @ViewBuilder content: () -> Content) {}; public var body: Never { fatalError() } }
public struct Section<Content: View>: View {
    public init(@ViewBuilder content: () -> Content) {}
    public init<H: View>(header: H, @ViewBuilder content: () -> Content) {}
    public init<F: View>(footer: F, @ViewBuilder content: () -> Content) {}
    public init<H: View, F: View>(header: H, footer: F, @ViewBuilder content: () -> Content) {}
    public var body: Never { fatalError() }
}
public struct Picker<SelectionValue: Hashable, Content: View>: View {
    public init<S: StringProtocol>(_ title: S, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {}
    public var body: Never { fatalError() }
}
public struct ForEach<Data: RandomAccessCollection, ID: Hashable, Content: View>: View {
    public init(_ data: Data, id: KeyPath<Data.Element, ID>, @ViewBuilder content: @escaping (Data.Element) -> Content) {}
    public var body: Never { fatalError() }
}

extension View {
    public func font(_ f: Font?) -> ModifiedView<Self> { ModifiedView() }
    public func foregroundColor(_ c: Color?) -> ModifiedView<Self> { ModifiedView() }
    public func multilineTextAlignment(_ a: TextAlignment) -> ModifiedView<Self> { ModifiedView() }
    public func disabled(_ d: Bool) -> ModifiedView<Self> { ModifiedView() }
    public func textContentType(_ t: UITextContentType?) -> ModifiedView<Self> { ModifiedView() }
    public func autocorrectionDisabled(_ d: Bool = true) -> ModifiedView<Self> { ModifiedView() }
    public func textInputAutocapitalization(_ a: TextInputAutocapitalization?) -> ModifiedView<Self> { ModifiedView() }
    public func keyboardType(_ k: UIKeyboardType) -> ModifiedView<Self> { ModifiedView() }
    public func navigationTitle<S: StringProtocol>(_ t: S) -> ModifiedView<Self> { ModifiedView() }
    public func tag<T: Hashable>(_ t: T) -> ModifiedView<Self> { ModifiedView() }
    public func id<T: Hashable>(_ t: T) -> ModifiedView<Self> { ModifiedView() }
    public func overlay<V: View>(@ViewBuilder content: () -> V) -> ModifiedView<Self> { ModifiedView() }
    public func toolbar<V: View>(@ViewBuilder content: () -> V) -> ModifiedView<Self> { ModifiedView() }
    public func environmentObject<O: ObservableObject>(_ o: O) -> ModifiedView<Self> { ModifiedView() }
    public func alert<S: StringProtocol, A: View, M: View>(_ title: S, isPresented: Binding<Bool>, @ViewBuilder actions: () -> A,
                                                         @ViewBuilder message: () -> M) -> ModifiedView<Self> { ModifiedView() }
}

@MainActor open class UIHostingController<Content: View>: UIViewController {
    public init(rootView: Content) { super.init() }
}
