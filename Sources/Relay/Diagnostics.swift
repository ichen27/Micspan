import Foundation
import CoreAudio

enum Diagnostics {
    /// Send a two-second synthetic signal through the normal transport, without
    /// constructing a microphone. This command is for use while the sender is closed.
    static func sendTest() throws -> Bool {
        let pair = try Pairing.load()
        guard pair.role == .send else { throw RelayError("Test tone requires the sending Mac.") }
        var link: Link!
        var began = false, finished = false, delivered = false
        var peak = 0.0
        link = Link(pair, update: { state in
            guard !finished else { return }
            if !began && state.ready {
                print("Peer ready, network RTT \(state.rtt ?? 0) ms")
                began = link.begin(.tone) != nil
            } else if began {
                peak = max(peak, state.remoteLevel)
                if state.mode == .muted {
                    print("Receiver peak \(peak), recovered \(state.recovered), lost \(state.lost), reading \(state.reading)")
                    delivered = peak > 0.10 && peak < 0.25
                    finished = true
                }
            }
        }, interrupted: {})
        link.start()
        let end = Date().addingTimeInterval(9)
        while !finished && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        link.stop()
        link = nil
        return delivered
    }

    static func run(_ argv: [String]) throws -> Int32? {
        guard let command = argv.first else { return nil }
        switch command {
        case "--configure":
            guard argv.count == 4, let role = Role(rawValue: argv[1]), let key = readLine() else {
                throw RelayError("Usage: --configure send|receive LOCAL_IP PEER_IP (read key from standard input)")
            }
            let pair = try Pairing(role: role, local: argv[2], peer: argv[3], secret: key)
            guard Pairing.currentIP == pair.local else { throw RelayError("Check the local Tailscale IP address.") }
            try pair.save()
            print("Saved pairing for \(role.rawValue) mode. Relaunch the app to apply it.")
            return 0
        case "--test-tone": return try sendTest() ? 0 : 1
        case "--check":
            let pair = try Pairing.load()
            let state = VirtualInput.status()
            let bound = pair.local == Pairing.currentIP
            print("Role \(pair.role.rawValue), local address available \(bound), virtual input installed \(state.installed), in use \(state.reading)")
            return bound && (pair.role == .send || state.installed) ? 0 : 1
        default: return nil
        }
    }
}
