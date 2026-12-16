import Foundation
import CryptoKit
import Darwin

struct RelayError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Role: String, Codable, CaseIterable {
    case send, receive
}

struct Pairing: Codable {
    let role: Role
    let local: String
    let peer: String
    let key: Data

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.ichen27.MicRelay", isDirectory: true)
    static let file = directory.appendingPathComponent("pairing.json")

    static func generate() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    init(role: Role, local: String, peer: String, secret: String) throws {
        guard Self.valid(local), Self.valid(peer), local != peer else {
            throw RelayError("Enter two different Tailscale IPv4 addresses (100.64–100.127).")
        }
        guard let data = Data(base64Encoded: secret.trimmingCharacters(in: .whitespacesAndNewlines)),
              data.count == 32 else { throw RelayError("Paste the full pairing key from the other Mac.") }
        self.role = role
        self.local = local
        self.peer = peer
        self.key = data
    }

    static func valid(_ address: String) -> Bool {
        var value = in_addr()
        guard !address.utf8.contains(0), inet_pton(AF_INET, address, &value) == 1 else { return false }
        return (UInt32(bigEndian: value.s_addr) & 0xffc00000) == 0x64400000
    }

    static var currentIP: String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == AF_INET,
                  String(cString: item.pointee.ifa_name).hasPrefix("utun") else { continue }
            var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &bytes,
                              socklen_t(bytes.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: bytes)
            if valid(ip) { return ip }
        }
        return nil
    }

    static func load() throws -> Pairing {
        let value = try JSONDecoder().decode(Pairing.self, from: Data(contentsOf: file))
        return try Pairing(role: value.role, local: value.local, peer: value.peer,
                           secret: value.key.base64EncodedString())
    }

    func save() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Self.directory.path)
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
    }
}

/// UDP connect filters incoming datagrams to the paired IP and port.
/// Application-layer authentication is still required for every frame.
final class DatagramPort {
    let fd: Int32
    private let source: DispatchSourceRead
    init(pair: Pairing, queue: DispatchQueue, read: @escaping (Data) -> Void) throws {
        let localFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard localFD >= 0 else { throw RelayError("Unable to open a UDP socket.") }
        func endpoint(_ ip: String, bindLocal: Bool) -> Int32 {
            var address = Self.address(ip, port: 49385)
            return withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    let size = socklen_t(MemoryLayout<sockaddr_in>.size)
                    return bindLocal ? Darwin.bind(localFD, $0, size) : Darwin.connect(localFD, $0, size)
                }
            }
        }
        guard endpoint(pair.local, bindLocal: true) == 0, endpoint(pair.peer, bindLocal: false) == 0,
              fcntl(localFD, F_SETFL, O_NONBLOCK) != -1 else {
            let busy = errno == EADDRINUSE
            close(localFD)
            throw RelayError(busy ? "Port 49385 in use. Close the other copy." : "Waiting for the paired Tailscale address.")
        }
        fd = localFD
        source = DispatchSource.makeReadSource(fileDescriptor: localFD, queue: queue)
        source.setCancelHandler { close(localFD) }
        source.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 1200)
            for _ in 0..<64 {
                let n = recv(localFD, &bytes, bytes.count, 0)
                guard n > 0 else { break }
                read(Data(bytes.prefix(n)))
            }
        }
        source.resume()
    }

    func send(_ packet: Data) {
        _ = packet.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    deinit { source.cancel() }

    static func address(_ ip: String, port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &addr.sin_addr)
        return addr
    }
}
