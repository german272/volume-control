import Darwin
import Foundation

/// Discord's local RPC transport: a Unix socket at $TMPDIR/discord-ipc-N.
/// Each frame is [opcode: Int32 LE][length: Int32 LE][JSON payload].
final class DiscordIPC {
    enum Opcode: Int32 { case handshake = 0, frame = 1, close = 2, ping = 3, pong = 4 }

    /// Both callbacks are delivered on the main queue.
    var onMessage: ((Opcode, [String: Any]) -> Void)?
    var onClose: ((String) -> Void)?

    private var fd: Int32 = -1
    private let writeQueue = DispatchQueue(label: "VolumeMixer.discord.write")
    private var generation = 0

    var isConnected: Bool { fd >= 0 }

    static func socketPaths() -> [String] {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        return (0..<10).map { (base as NSString).appendingPathComponent("discord-ipc-\($0)") }
    }

    func connect() -> Bool {
        disconnect()
        for path in Self.socketPaths() where FileManager.default.fileExists(atPath: path) {
            let sock = socket(AF_UNIX, SOCK_STREAM, 0)
            guard sock >= 0 else { continue }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                let bytes = Array(path.utf8.prefix(raw.count - 1))
                raw.copyBytes(from: bytes)
                raw[bytes.count] = 0
            }
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            } == 0
            if ok {
                var on: Int32 = 1
                setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                fd = sock
                generation += 1
                startReader(sock, generation: generation)
                return true
            }
            close(sock)
        }
        return false
    }

    func disconnect() {
        guard fd >= 0 else { return }
        generation += 1
        shutdown(fd, SHUT_RDWR)
        close(fd)
        fd = -1
    }

    func send(_ op: Opcode, _ payload: [String: Any]) {
        let sock = fd
        guard sock >= 0, let json = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var frame = Data()
        withUnsafeBytes(of: op.rawValue.littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: Int32(json.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(json)
        writeQueue.async {
            frame.withUnsafeBytes { buf in
                var sent = 0
                while sent < buf.count {
                    let n = Darwin.write(sock, buf.baseAddress! + sent, buf.count - sent)
                    if n <= 0 { return }
                    sent += n
                }
            }
        }
    }

    private func startReader(_ sock: Int32, generation gen: Int) {
        let thread = Thread { [weak self] in
            func readExactly(_ count: Int) -> Data? {
                var data = Data(count: count)
                var got = 0
                let ok = data.withUnsafeMutableBytes { buf -> Bool in
                    while got < count {
                        let n = Darwin.read(sock, buf.baseAddress! + got, count - got)
                        if n <= 0 { return false }
                        got += n
                    }
                    return true
                }
                return ok ? data : nil
            }

            var reason = "соединение закрыто"
            while true {
                guard let header = readExactly(8) else { break }
                let op = header.withUnsafeBytes { Int32(littleEndian: $0.load(fromByteOffset: 0, as: Int32.self)) }
                let len = header.withUnsafeBytes { Int32(littleEndian: $0.load(fromByteOffset: 4, as: Int32.self)) }
                guard len >= 0, len < 16 << 20, let body = readExactly(Int(len)) else { break }
                let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                guard let opcode = Opcode(rawValue: op) else { continue }
                if opcode == .close {
                    reason = json["message"] as? String ?? reason
                    break
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    if opcode == .ping { self.send(.pong, json) } else { self.onMessage?(opcode, json) }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.disconnect()
                self.onClose?(reason)
            }
        }
        thread.name = "VolumeMixer.discord.read"
        thread.start()
    }
}
