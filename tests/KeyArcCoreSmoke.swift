import Foundation

@main
struct KeyArcCoreSmoke {
    static func main() throws {
        precondition(KeyArcCoreBridge.isCompatible)
        precondition(MemoryLayout<KeyArcKvmInput>.size == 24)
        precondition(MemoryLayout<KeyArcKvmAction>.size == 48)
        precondition(MemoryLayout<KeyArcKvmPlatformResult>.size == 32)
        var handle: OpaquePointer?
        precondition(keyarc_core_create(nil, 0, &handle) == 0)
        precondition(keyarc_core_start(handle) == 0)

        let command = Array(#"{"cmd":"status"}"#.utf8)
        let result = command.withUnsafeBufferPointer {
            keyarc_core_command(handle, 7, $0.baseAddress, $0.count)
        }
        precondition(result == 0)
        var action = KeyArcKvmAction()
        var required = 0
        let deadline = DispatchTime.now() + .seconds(2)
        while true {
            let status = keyarc_core_poll(handle, &action, nil, 0, &required)
            if status == 5 { break }
            precondition(status == 1 && DispatchTime.now() < deadline)
            Thread.sleep(forTimeInterval: 0.005)
        }
        var bytes = [UInt8](repeating: 0, count: required)
        let status = bytes.withUnsafeMutableBufferPointer {
            keyarc_core_poll(handle, &action, $0.baseAddress, $0.count, &required)
        }
        precondition(status == 0 && action.tag == 103 && action.request_id == 7)
        let json = try JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any]
        precondition(json?["mode"] as? String == "local")
        precondition(json?["enabled"] as? Bool == false)
        precondition(keyarc_core_stop(handle) == 0)
        precondition(keyarc_core_destroy(handle) == 0)
        print("PASS Swift → Rust C ABI lifecycle, layout and status")
    }
}
