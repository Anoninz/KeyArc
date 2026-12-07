import Carbon
import Foundation
import Network
import Security

// Native host for the shared core. The control queue is the sole poller;
// the tap only calls the fixed-layout, nonblocking input entry point.
final class KVMController {
    private struct Snapshot: Decodable {
        let mode: String
        let peer: UUID?
        let generation: UInt64
        let epoch: UInt32?
        let enabled: Bool
    }

    private let router: InputRouter
    private let queue = DispatchQueue(label: "local.keyarc.kvm.control", autoreleaseFrequency: .workItem)
    private let path = NWPathMonitor()
    private var observedPath = false
    private var handle: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var prepared: InputRouter.Lease?
    private var sequence: UInt64 = 0
    private var screenGeneration: UInt32 = 1
    private var advertisedGeneration: UInt32 = 0
    private var lastReady = false
    private var enabled = false
    private var activeSession = true
    private var stopping = false
    private var nextStatus: UInt64 = 0
    private var nextReadiness: UInt64 = 0
    private let onEnabled: (Bool) -> Void

    init(router: InputRouter, onEnabled: @escaping (Bool) -> Void) {
        self.router = router
        self.onEnabled = onEnabled
    }

    func start() {
        queue.async { [self] in
            guard !stopping, handle == nil, KeyArcCoreBridge.isCompatible else { return }
            do {
                let folder = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: false)
                    .appendingPathComponent("KeyArc/KVM", isDirectory: true)
                try open(folder)
            } catch {
                NSLog("KeyArc: could not start device-sharing core (%@).", (error as NSError).domain)
            }
        }
    }

    private func open(_ folder: URL) throws {
        var settings = try KVMIdentity.loadOrCreate()
        settings["configPath"] = folder.appendingPathComponent("kvm.json").path
        settings["trustPath"] = folder.appendingPathComponent("trust.json").path
        var json = try JSONSerialization.data(withJSONObject: settings)
        defer { json.resetBytes(in: json.startIndex..<json.endIndex) }
        var core: OpaquePointer?
        let status = json.withUnsafeBytes {
            keyarc_core_create($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &core)
        }
        guard status == 0, let core else { throw Error.core }
        guard keyarc_core_start(core) == 0 else {
            _ = keyarc_core_destroy(core)
            throw Error.core
        }
        handle = core
        router.attach(send: { record in
            var input = record
            return keyarc_core_try_push_input(core, &input) == 0
        }, revoked: { [weak self] in
            guard let self else { return }
            self.queue.async { self.revoke() }
        })
        path.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            if self.observedPath { self.revoke(); _ = self.send(["cmd": "network_changed"]) }
            self.observedPath = true
        }
        path.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.poll() }
        self.timer = timer
        timer.resume()
    }

    // Native switching seam for M1-3. No hardware cursor operation is
    // needed to exercise the capture handshake and route a lease.
    func switchTo(_ peer: UUID) {
        queue.async { [self] in
            _ = send(["cmd": "switch", "target": peer.uuidString.lowercased(), "edge": 4, "position": 0])
        }
    }

    func setSessionActive(_ active: Bool, sleeping: Bool = false) {
        if !active { router.returnLocal() }
        queue.async { [self] in
            guard activeSession != active || sleeping else { return }
            activeSession = active
            if !active { revoke() }
            _ = send(["cmd": active ? "resume" : "suspend"])
        }
    }

    func displaysChanged() {
        router.returnLocal()
        queue.async { [self] in
            screenGeneration &+= 1
            revoke()
            updateReadiness()
        }
    }

    func stop() {
        router.returnLocal()
        let core = queue.sync {
            stopping = true
            prepared = nil
            return handle
        }
        guard let core else { return }
        // The Rust worker can wait for RestoreCapture; the poller must stay
        // alive until stop returns. Remove the tap's handle reference before destroy.
        _ = keyarc_core_stop(core)
        queue.sync {
            timer?.cancel()
            timer = nil
            path.cancel()
            router.attach(send: { _ in false }, revoked: {})
            _ = keyarc_core_destroy(core)
            handle = nil
        }
    }

    private func revoke() {
        prepared = nil
        router.returnLocal()
        _ = send(["cmd": "return"])
    }

    private func send(_ command: [String: Any]) -> Bool {
        guard let handle, !stopping, let bytes = try? JSONSerialization.data(withJSONObject: command) else { return false }
        sequence &+= 1
        return bytes.withUnsafeBytes {
            keyarc_core_command(handle, sequence, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) == 0
        }
    }

    private func updateReadiness() {
        guard let handle else { return }
        let ready = activeSession && router.isRunning && !IsSecureEventInputEnabled()
        guard ready != lastReady || advertisedGeneration != screenGeneration else { return }
        if !ready { revoke() }
        var result = KeyArcKvmPlatformResult(generation: 0, action_id: 0, epoch: 0,
                                            screen_gen: screenGeneration, flags: ready ? 2 : 0, tag: 1, reserved: 0)
        if keyarc_core_platform_result(handle, &result) == 0 {
            lastReady = ready
            advertisedGeneration = screenGeneration
        }
    }

    private var pollBuffer = [UInt8](repeating: 0, count: 4096)

    private func poll() {
        guard let handle else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if !stopping {
            if now >= nextReadiness {
                nextReadiness = now + 100_000_000
                updateReadiness()
            }
            if now >= nextStatus {
                nextStatus = now + (prepared == nil ? 100_000_000 : 5_000_000)
                _ = send(["cmd": "status"])
            }
        }
        for _ in 0..<32 {
            var action = KeyArcKvmAction()
            var required = 0
            let code = pollBuffer.withUnsafeMutableBufferPointer {
                keyarc_core_poll(handle, &action, $0.baseAddress, $0.count, &required)
            }
            if code == 5, required <= 256 * 1024 {
                pollBuffer = [UInt8](repeating: 0, count: required)
                continue
            }
            guard code == 0 else { return }
            switch action.tag {
            case 2:
                let lease = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
                let ready = !stopping && lastReady && !IsSecureEventInputEnabled() && router.prepare(lease)
                if ready { prepared = lease; nextStatus = 0 }
                acknowledge(action, ready, handle: handle)
            case 3:
                let lease = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
                router.returnLocal(lease: lease)
                if prepared == lease { prepared = nil }
                acknowledge(action, true, handle: handle)
            case 1, 4, 5:
                acknowledge(action, false, handle: handle)
            case 103 where !stopping:
                if let state = try? JSONDecoder().decode(Snapshot.self, from: Data(pollBuffer.prefix(required))) {
                    if enabled != state.enabled {
                        enabled = state.enabled
                        let callback = onEnabled
                        DispatchQueue.main.async { callback(state.enabled) }
                    }
                    if state.mode == "remote", let peer = state.peer, let epoch = state.epoch {
                        let lease = InputRouter.Lease(generation: state.generation, epoch: epoch)
                        if prepared == lease && (IsSecureEventInputEnabled() || !router.activate(lease, peer: peer)) { revoke() }
                    }
                }
            default: break
            }
        }
    }

    private func acknowledge(_ action: KeyArcKvmAction, _ ok: Bool, handle: OpaquePointer) {
        var result = KeyArcKvmPlatformResult(generation: action.generation, action_id: action.action_id,
                                            epoch: action.epoch, screen_gen: 0, flags: ok ? 1 : 0, tag: 0, reserved: 0)
        if keyarc_core_platform_result(handle, &result) != 0 {
            revoke()
        }
    }

    private enum Error: Swift.Error { case core }
}

private enum KVMIdentity {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.keyarc.KeyArc.kvm",
         kSecAttrAccount as String: "device-identity-v1"]
    }

    static func loadOrCreate() throws -> [String: Any] {
        var result: CFTypeRef?
        let lookup = query.merging([kSecReturnData as String: true]) { left, _ in left }
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, var data = result as? Data {
            defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
            return try decode(data)
        }
        guard status == errSecItemNotFound else { throw error(status) }

        var data = Data(count: 4096)
        var length = 0
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        let generated = data.withUnsafeMutableBytes {
            keyarc_core_generate_identity($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &length)
        }
        guard generated == 0 else { throw error(errSecInternalError) }
        data.count = length
        let attributes = query.merging([kSecValueData as String: data]) { left, _ in left }
        let stored = SecItemAdd(attributes as CFDictionary, nil)
        if stored == errSecDuplicateItem { return try loadOrCreate() }
        guard stored == errSecSuccess else { throw error(stored) }
        return try decode(data)
    }

    private static func decode(_ data: Data) throws -> [String: Any] {
        guard let identity = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw error(errSecDecode)
        }
        return identity
    }

    private static func error(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}
