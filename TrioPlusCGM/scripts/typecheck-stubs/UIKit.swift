// Linux typecheck stand-in: only the declarations Trio++ adapter code uses.
@_exported import Foundation
open class UIImage: @unchecked Sendable { public init?(systemName: String) {} }
@MainActor open class UIViewController { public init() {} }
@MainActor open class UINavigationController: UIViewController {
    public override init() { super.init() }
    open func setViewControllers(_ controllers: [UIViewController], animated: Bool) {}
}
public struct UITextContentType: Sendable { public static let username = UITextContentType(), password = UITextContentType() }
public enum UIKeyboardType: Sendable { case `default`, emailAddress, phonePad, numberPad }
public final class UIApplication { public static let shared = UIApplication() }
