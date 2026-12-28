// Linux typecheck stand-in for Combine. On Linux, XDripDrivers already declares
// ObservableObject and @Published (Compat/LinuxObjCCompat.swift) for the imported drivers;
// re-exporting them keeps a single declaration, as Combine is a single module on iOS.
@_exported import Foundation
@_exported import XDripDrivers
