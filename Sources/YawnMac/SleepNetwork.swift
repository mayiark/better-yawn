import Foundation
import IOKit

/// Whether macOS can keep a connection alive while the Mac sleeps. It leaves that to the network hardware, usually the Wi-Fi.
public enum SleepNetwork {
    /// Goes by the network the connection leaves by, so a VPN only counts if this connection goes through it, and a cable
    /// only if this connection uses it.
    public static func keeps(connectionFrom address: String) -> Bool { interfaces(with: address).contains(where: canKeep) }

    /// What macOS itself looks for before it sleeps. A VPN has no hardware at all, and most network adapters can't do it.
    static func canKeep(_ interface: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, interface))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IORegistryEntrySearchCFProperty(service, kIOServicePlane, "mDNS_Keepalive" as CFString, nil,
                                               IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) != nil
    }

    /// The names of the networks, like en0, on which this Mac has this IPv4 address.
    static func interfaces(with address: String) -> [String] {
        var wanted = in_addr(), first: UnsafeMutablePointer<ifaddrs>?
        guard inet_pton(AF_INET, address, &wanted) == 1, getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first) { $0?.pointee.ifa_next }.compactMap { entry in
            guard let entry = entry?.pointee, let own = entry.ifa_addr, own.pointee.sa_family == AF_INET else { return nil }
            let number = own.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return number == wanted.s_addr ? String(cString: entry.ifa_name) : nil
        }
    }
}
