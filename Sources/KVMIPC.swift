import Darwin
import Foundation
import Synchronization

enum KVMIPC {
    static let limit = 65_536

    struct Request: Codable {
        let v: Int
        let id: String
        let cmd: String
        let args: [String: String]

        var target: String? { args["target"] }
        var valid: Bool {
            guard !id.isEmpty, id.utf8.count <= 96, !id.utf8.contains(where: { $0 < 32 }) else { return false }
            switch cmd {
            case "switch", "pair": return args.count == 1 && target.map { !$0.isEmpty && $0.utf8.count <= 512 } == true
            case "return", "status", "devices", "enable", "disable", "doctor": return args.isEmpty
            default: return false
            }
        }

        func response(_ code: Int = 0, data: [String: Any] = [:], detail: String? = nil, machineCode: String? = nil) -> [String: Any] {
            var result: [String: Any] = ["v": 1, "id": id, "ok": code == 0]
            if code == 0 {
                result["data"] = data
            } else {
                let errors = ["OK", "INTERNAL", "INVALID_ARGUMENT", "NOT_RUNNING", "UNAUTHORIZED",
                              "PEER_OFFLINE", "TIMEOUT", "PLATFORM_UNAVAILABLE", "IPC_VERSION"]
                let messages = ["Success", "Internal or storage error", "Invalid or ambiguous target",
                                "KeyArc is not running or IPC is unavailable", "Device not authorized",
                                "Peer offline, busy or unreachable", "Request timed out",
                                "Platform or sharing is unavailable", "Incompatible IPC version"]
                result["error"] = ["code": machineCode ?? errors[code], "message": detail ?? messages[code], "exitCode": code]
                if !data.isEmpty { result["data"] = data }
            }
            return result
        }
    }

    enum Failure: Error {
        case unavailable, invalid, timeout, duplicate
        case startup(String)
    }

    static func directory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KeyArc", isDirectory: true)
        if base.appendingPathComponent("control.sock").path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) {
            return base
        }
        return URL(fileURLWithPath: "/tmp/keyarc-\(getuid())", isDirectory: true)
    }

    static func metadata(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    static func privateDirectory(_ path: String, create: Bool) -> Bool {
        guard let fd = openPrivateDirectory(path, create: create) else { return false }
        close(fd)
        return true
    }

    static func openPrivateDirectory(_ path: String, relativeTo parent: Int32 = AT_FDCWD, create: Bool) -> Int32? {
        if create && mkdirat(parent, path, 0o700) != 0 && errno != EEXIST { return nil }
        let fd = openat(parent, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var opened = stat()
        var current = stat()
        guard fstat(fd, &opened) == 0, opened.st_uid == getuid(), opened.st_mode & S_IFMT == S_IFDIR,
              opened.st_mode & 0o7777 == 0o700 || (create && fchmod(fd, 0o700) == 0),
              fstatat(parent, path, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == opened.st_dev, current.st_ino == opened.st_ino,
              current.st_uid == getuid(), current.st_mode & S_IFMT == S_IFDIR,
              current.st_mode & 0o7777 == 0o700 else {
            close(fd)
            return nil
        }
        return fd
    }

    static func privateSocket(_ path: String) -> Bool {
        guard let info = metadata(path) else { return false }
        return ownSocket(info) && info.st_mode & 0o777 == 0o600
    }

    private static func ownSocket(_ info: stat) -> Bool {
        info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFSOCK
    }

    private static func privateLock(_ info: stat) -> Bool {
        info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFREG &&
            info.st_mode & 0o777 == 0o600 && info.st_nlink == 1
    }

    private static func unavailableCheck(directory: URL, path: String) -> String {
        if metadata(directory.path) != nil && !privateDirectory(directory.path, create: false) {
            return "unsafeDirectory"
        }
        if let lock = metadata(directory.appendingPathComponent("control.lock").path), !privateLock(lock) {
            return "unsafeLock"
        }
        if metadata(path) != nil && !privateSocket(path) { return "unsafeSocket" }
        return "endpointUnavailable"
    }

    static func address<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.invalid }
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(length)) }
        }
    }

    static func sameUser(_ fd: Int32) -> Bool {
        var uid = uid_t()
        var gid = gid_t()
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func prepare(_ fd: Int32) {
        var flag: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    static func wait(_ fd: Int32, _ events: Int16, until deadline: UInt64) throws {
        while now() <= deadline {
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, Int32(clamping: deadline - min(deadline, now())))
            if result > 0 { return }
            if result == 0 { break }
            if errno != EINTR { throw Failure.unavailable }
        }
        throw Failure.timeout
    }

    static func readLine(_ fd: Int32, until deadline: UInt64) throws -> Data {
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while data.count < limit {
            try wait(fd, Int16(POLLIN), until: deadline)
            let count = read(fd, &bytes, min(bytes.count, limit - data.count))
            if count == 0 { throw Failure.unavailable }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw Failure.unavailable
            }
            if let end = bytes.prefix(count).firstIndex(of: 10) {
                guard end == count - 1 else { throw Failure.invalid }
                data.append(contentsOf: bytes.prefix(end))
                return data
            }
            data.append(contentsOf: bytes.prefix(count))
        }
        throw Failure.invalid
    }

    static func writeLine(_ fd: Int32, _ data: Data, until deadline: UInt64) throws {
        guard data.count < limit else { throw Failure.invalid }
        let line = data + Data([10])
        try line.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { throw Failure.invalid }
            var sent = 0
            while sent < bytes.count {
                try wait(fd, Int16(POLLOUT), until: deadline)
                let count = write(fd, address.advanced(by: sent), bytes.count - sent)
                if count <= 0 {
                    if errno == EAGAIN || errno == EINTR { continue }
                    throw Failure.unavailable
                }
                sent += count
            }
        }
    }

    static func invoke(_ request: Request, directory: URL = directory()) -> [String: Any] {
        let path = directory.appendingPathComponent("control.sock").path
        let connectUntil = now() + 500
        repeat {
            if privateDirectory(directory.path, create: false), privateSocket(path) {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                if fd >= 0 {
                    defer { close(fd) }
                    prepare(fd)
                    if (try? address(path, { connect(fd, $0, $1) })) == 0, sameUser(fd) {
                        let deadline = now() + (request.cmd == "pair" ? 65_000 : (request.cmd == "switch" ? 3500 : 2_000))
                        do {
                            try writeLine(fd, JSONEncoder().encode(request), until: deadline)
                            let data = try readLine(fd, until: deadline)
                            guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  response["v"] as? Int == 1, response["id"] as? String == request.id,
                                  response["ok"] is Bool else { return request.response(8) }
                            return response
                        } catch { return request.response(6) }
                    }
                }
            }
            usleep(25_000)
        } while now() < connectUntil
        if request.cmd == "doctor" {
            return request.response(3, data: ["checks": [
                "ipcAvailable": false, "kvmAvailable": false,
                "ipcIssue": unavailableCheck(directory: directory, path: path),
            ]])
        }
        return request.response(3)
    }

    static func matchingDevices(_ target: String, aliases: [String: String],
                                trusted: [String: [String: Any]], discovered: [[String: Any]]) -> [String] {
        if let id = UUID(uuidString: target) { return [id.uuidString.lowercased()] }
        var matches = Set(aliases.filter { $0.value == target }.keys.map { $0.lowercased() })
        if !matches.isEmpty { return matches.sorted() }
        matches.formUnion(trusted.filter { $0.value["displayName"] as? String == target }.keys.map { $0.lowercased() })
        matches.formUnion(discovered.compactMap { $0["name"] as? String == target ? ($0["id"] as? String)?.lowercased() : nil })
        return matches.sorted()
    }

    static func exitCode(_ response: [String: Any]) -> Int {
        if response["ok"] as? Bool == true { return 0 }
        return ((response["error"] as? [String: Any])?["exitCode"] as? Int).flatMap {
            (1...8).contains($0) ? $0 : nil
        } ?? 8
    }

    static func cli(_ arguments: [String], directory: URL = directory()) -> Int32 {
        let json = arguments.contains("--json")
        let args = arguments.filter { $0 != "--json" }
        let request = Request(v: 1, id: UUID().uuidString, cmd: args.first ?? "",
                              args: args.count == 2 ? ["target": args[1]] : [:])
        let response = args.count <= 2 && request.valid ? invoke(request, directory: directory) : request.response(2)
        let code = exitCode(response)
        if json || code == 0 {
            let options: JSONSerialization.WritingOptions = json ? [.sortedKeys] : [.sortedKeys, .prettyPrinted]
            if let data = try? JSONSerialization.data(withJSONObject: response, options: options) {
                FileHandle.standardOutput.write(data + Data([10]))
            }
        } else {
            let message = (response["error"] as? [String: Any])?["message"] as? String ?? "IPC error"
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
        return Int32(code)
    }

    final class Connection {
        let deadline: UInt64
        private let cancelled = Atomic(false)
        init(deadline: UInt64) { self.deadline = deadline }
        var active: Bool { !cancelled.load(ordering: .acquiring) && now() < deadline }
        func cancel() { cancelled.store(true, ordering: .releasing) }
    }

    // Both builds must exclude each other, even when there is no IPC endpoint.
    final class InstanceLock {
        private let fd: Int32

        init(directory: URL = KVMIPC.directory()) throws {
            guard privateDirectory(directory.path, create: true) else { throw Failure.startup("unsafe or unavailable control directory") }
            let lock = open(directory.appendingPathComponent("control.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard lock >= 0 else { throw Failure.startup("could not open control lock (errno \(errno))") }
            var acquired = false
            defer { if !acquired { close(lock) } }
            var info = stat()
            guard fstat(lock, &info) == 0, privateLock(info) else {
                throw Failure.startup("unsafe control lock")
            }
            while flock(lock, LOCK_EX | LOCK_NB) != 0 {
                let error = errno
                if error == EINTR { continue }
                if error == EWOULDBLOCK { throw Failure.duplicate }
                throw Failure.startup("could not acquire control lock (errno \(error))")
            }
            fd = lock
            acquired = true
        }

        deinit { close(fd) }
    }

    final class Server {
        typealias Handler = (Request, Connection, @escaping ([String: Any]) -> Void) -> Void
        private let queue = DispatchQueue(label: "local.keyarc.kvm.ipc")
        private let workers = DispatchQueue(label: "local.keyarc.kvm.ipc.clients", attributes: .concurrent)
        private let slots = DispatchSemaphore(value: 8)
        private let source: DispatchSourceRead
        private let handler: Handler

        init(directory: URL = KVMIPC.directory(), handler: @escaping Handler) throws {
            self.handler = handler
            let path = directory.appendingPathComponent("control.sock").path
            let lock = try InstanceLock(directory: directory)
            if let stale = metadata(path) {
                guard KVMIPC.ownSocket(stale), unlink(path) == 0 else {
                    throw Failure.startup("unsafe or unavailable control socket")
                }
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.startup("could not create control socket (errno \(errno))") }
            var bound = false
            var ownSocket = false
            defer {
                if !ownSocket {
                    close(fd)
                    if bound { unlink(path) }
                }
            }
            prepare(fd)
            guard try address(path, { bind(fd, $0, $1) }) == 0 else { throw Failure.startup("could not bind control socket (errno \(errno))") }
            bound = true
            guard chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { throw Failure.startup("could not secure or listen on control socket (errno \(errno))") }
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            ownSocket = true
            source.setEventHandler { [weak self] in self?.acceptConnections(fd) }
            let endpoint = path
            source.setCancelHandler {
                close(fd)
                if privateSocket(endpoint) { unlink(endpoint) }
                withExtendedLifetime(lock) {}
            }
            source.resume()
        }

        private func acceptConnections(_ listener: Int32) {
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                guard sameUser(client), slots.wait(timeout: .now()) == .success else { close(client); continue }
                prepare(client)
                workers.async { [handler, slots] in
                    defer { close(client); slots.signal() }
                    Self.serve(client, handler: handler)
                }
            }
        }

        private static func serve(_ fd: Int32, handler: Handler) {
            guard let data = try? readLine(fd, until: now() + 500),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let request = try? JSONDecoder().decode(Request.self, from: data) else { return }
            func send(_ output: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: output) else { return }
                let bytes = data.count < limit ? data : (try? JSONSerialization.data(withJSONObject: request.response(1)))
                if let bytes { try? writeLine(fd, bytes, until: now() + 100) }
            }
            guard request.v == 1 else { send(request.response(8)); return }
            guard request.valid, Set(fields.keys) == ["v", "id", "cmd", "args"] else {
                send(request.response(2)); return
            }
            let connection = Connection(deadline: now() + (request.cmd == "pair" ? 64_900 : 1_950))
            defer { connection.cancel() }
            let result = Reply()
            handler(request, connection) { value in result.set(value) }
            while connection.active {
                if result.ready.wait(timeout: .now() + .milliseconds(20)) == .success {
                    send(result.value)
                    return
                }
                var byte: UInt8 = 0
                if recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) >= 0 { return }
            }
            send(request.response(6))
        }

        private final class Reply {
            let ready = DispatchSemaphore(value: 0)
            var value: [String: Any] = [:]
            func set(_ value: [String: Any]) {
                self.value = value
                ready.signal()
            }
        }

        deinit { source.cancel() }
    }
}
