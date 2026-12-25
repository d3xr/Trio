// SPDX-License-Identifier: AGPL-3.0-or-later
// Linux-only test stand-in for the Security calls used by the imported drivers:
// secure random bytes and a process-local, in-memory generic-password store.
import Foundation

public typealias OSStatus = Int32
public typealias CFDictionary = NSDictionary
public typealias CFTypeRef = AnyObject
public typealias CFString = String
public let errSecSuccess: OSStatus = 0
public let errSecItemNotFound: OSStatus = -25300
public let errSecParam: OSStatus = -50

public struct SecRandomRef {}
public let kSecRandomDefault: SecRandomRef? = nil
public func SecRandomCopyBytes(_ rnd: SecRandomRef?, _ count: Int, _ bytes: UnsafeMutableRawPointer) -> Int32 {
    var generator = SystemRandomNumberGenerator()
    let buffer = bytes.bindMemory(to: UInt8.self, capacity: count)
    for i in 0 ..< count { buffer[i] = UInt8.random(in: 0 ... 255, using: &generator) }
    return errSecSuccess
}

public let kSecClass = "class"
public let kSecClassGenericPassword = "genp"
public let kSecAttrService = "svce"
public let kSecAttrAccount = "acct"
public let kSecAttrAccessible = "pdmn"
public let kSecAttrAccessibleAfterFirstUnlock = "ck"
public let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly = "cku"
public let kSecValueData = "v_Data"
public let kSecReturnData = "r_Data"
public let kSecMatchLimit = "m_Limit"
public let kSecMatchLimitOne = "m_LimitOne"

private let storeLock = NSLock()
private var store: [String: Data] = [:]
private func itemKey(_ query: NSDictionary) -> String {
    "\(query[kSecAttrService] as? String ?? "")|\(query[kSecAttrAccount] as? String ?? "")"
}

public func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard let data = attributes[kSecValueData] as? Data else { return errSecParam }
    storeLock.lock(); defer { storeLock.unlock() }
    store[itemKey(attributes)] = data
    return errSecSuccess
}

public func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    storeLock.lock(); defer { storeLock.unlock() }
    return store.removeValue(forKey: itemKey(query)) == nil ? errSecItemNotFound : errSecSuccess
}

public func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    storeLock.lock(); defer { storeLock.unlock() }
    guard let data = store[itemKey(query)] else { return errSecItemNotFound }
    result?.pointee = data as NSData
    return errSecSuccess
}

/// Test helper: forget every stored item.
public func TrioPlusTestKeychainReset() { storeLock.lock(); store = [:]; storeLock.unlock() }
