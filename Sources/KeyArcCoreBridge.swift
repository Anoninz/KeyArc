import Foundation

enum KeyArcCoreBridge {
    static let isCompatible = keyarc_core_abi_version() == 1

    static func validateABI() {
        if !isCompatible {
            let message = "KeyArc: unsupported KVM core ABI; device sharing is unavailable.\n"
            FileHandle.standardError.write(Data(message.utf8))
        }
    }
}
