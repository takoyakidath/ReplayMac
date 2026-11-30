import Foundation
import Network

/// Which peers the companion servers will talk to at all.
///
/// The listeners bind every interface (Network.framework has no simple
/// "LAN only" switch), so the remote address is checked instead. Only
/// loopback, RFC 1918 private, link-local and IPv6 unique-local addresses are
/// accepted: a phone on the same Wi-Fi always has one of these, while a peer
/// reaching the Mac over a public address (a directly assigned global IP,
/// an Internet-facing port forward) never does. Carrier-grade NAT space
/// (100.64.0.0/10, used by some VPN overlays) is deliberately rejected.
public enum CompanionNetworkPolicy {
    public static func isLocalPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return isLocalHost(host)
    }

    public static func isLocalHost(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            return isLocalIPv4(address)
        case .ipv6(let address):
            if let mapped = address.asIPv4 {
                return isLocalIPv4(mapped)
            }
            if address.isLoopback || address.isLinkLocal {
                return true
            }
            // fc00::/7 unique local addresses.
            guard let first = address.rawValue.first else { return false }
            return (first & 0xFE) == 0xFC
        case .name:
            // Incoming connections always carry a numeric address.
            return false
        @unknown default:
            return false
        }
    }

    static func isLocalIPv4(_ address: IPv4Address) -> Bool {
        let bytes = [UInt8](address.rawValue)
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (127, _): return true                    // loopback
        case (10, _): return true                     // 10.0.0.0/8
        case (172, 16...31): return true              // 172.16.0.0/12
        case (192, 168): return true                  // 192.168.0.0/16
        case (169, 254): return true                  // link-local
        default: return false
        }
    }

    /// A stable key for per-address rate limiting; nil for non-IP endpoints.
    public static func hostKey(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address):
            if let mapped = address.asIPv4 { return "\(mapped)" }
            return "\(address)"
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }
}
