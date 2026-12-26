// SPDX-License-Identifier: AGPL-3.0-or-later
// Linux-only test stand-in for the subset of Apple's CommonCrypto used by the
// imported drivers: single-shot AES in ECB mode, optionally PKCS7-padded.
// Never compiled for iOS. Block encryption is BoringSSL via swift-crypto.
import Crypto
import _CryptoExtras
import Foundation

public typealias CCOperation = UInt32
public typealias CCAlgorithm = UInt32
public typealias CCOptions = UInt32
public typealias CCCryptorStatus = Int32

public let kCCEncrypt = 0
public let kCCDecrypt = 1
public let kCCAlgorithmAES = 0
public let kCCOptionPKCS7Padding = 1
public let kCCOptionECBMode = 2
public let kCCSuccess = 0
public let kCCParamError = -4300
public let kCCBufferTooSmall = -4301
public let kCCDecodeError = -4304
public let kCCUnimplemented = -4305
public let kCCKeySizeAES128 = 16
public let kCCKeySizeAES192 = 24
public let kCCKeySizeAES256 = 32
public let kCCBlockSizeAES128 = 16

public func CCCrypt(
    _ op: CCOperation, _ alg: CCAlgorithm, _ options: CCOptions,
    _ key: UnsafeRawPointer?, _ keyLength: Int,
    _ iv: UnsafeRawPointer?,
    _ dataIn: UnsafeRawPointer?, _ dataInLength: Int,
    _ dataOut: UnsafeMutableRawPointer?, _ dataOutAvailable: Int,
    _ dataOutMoved: UnsafeMutablePointer<Int>?
) -> CCCryptorStatus {
    guard alg == CCAlgorithm(kCCAlgorithmAES), options & CCOptions(kCCOptionECBMode) != 0, iv == nil || true,
          let key, [16, 24, 32].contains(keyLength) else { return CCCryptorStatus(kCCUnimplemented) }
    let padded = options & CCOptions(kCCOptionPKCS7Padding) != 0
    let symmetricKey = SymmetricKey(data: Data(bytes: key, count: keyLength))
    var input = dataInLength > 0 && dataIn != nil ? [UInt8](UnsafeRawBufferPointer(start: dataIn, count: dataInLength)) : []
    let encrypt = op == CCOperation(kCCEncrypt)
    if encrypt, padded {
        let pad = 16 - input.count % 16
        input += [UInt8](repeating: UInt8(pad), count: pad)
    }
    guard input.count % 16 == 0 else { return CCCryptorStatus(kCCParamError) }
    var output: [UInt8] = []
    output.reserveCapacity(input.count)
    do {
        for start in stride(from: 0, to: input.count, by: 16) {
            var block = Array(input[start ..< start + 16])
            if encrypt { try AES.permute(&block, key: symmetricKey) } else { try AES.inversePermute(&block, key: symmetricKey) }
            output += block
        }
    } catch { return CCCryptorStatus(kCCParamError) }
    if !encrypt, padded {
        guard let last = output.last, last >= 1, last <= 16, output.count >= Int(last),
              output.suffix(Int(last)).allSatisfy({ $0 == last }) else { return CCCryptorStatus(kCCDecodeError) }
        output.removeLast(Int(last))
    }
    guard output.count <= dataOutAvailable, let dataOut else { return CCCryptorStatus(kCCBufferTooSmall) }
    output.withUnsafeBytes { dataOut.copyMemory(from: $0.baseAddress!, byteCount: output.count) }
    dataOutMoved?.pointee = output.count
    return CCCryptorStatus(kCCSuccess)
}
