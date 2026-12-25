import Foundation
import IOKit
import SystemConfiguration

/// Whether macOS can keep a connection alive while the Mac sleeps. It leaves that to the network hardware, usually the Wi-Fi.
public enum SleepNetwork {
    /// Looks at the network interface that this connection uses. So a VPN or a cable only
    /// matters if this connection goes through it.
    public static func keeps(connectionFrom address: String) -> Bool { keeps(connectionFrom: address, on: interfaces(with: address)) }

    static func keeps(connectionFrom address: String, on networks: [String], canKeep: (String) -> Bool = canKeep) -> Bool {
        !isTranslated(address) && networks.contains(where: canKeep)
    }

    /// Some networks only have IPv6, like the hotspot of an iPhone with some providers. There macOS gives itself
    /// an address from 192.0.0.0 to 192.0.0.7 (RFC 7335) and turns every IPv4 packet into IPv6. The Wi-Fi
    /// hardware doesn't do that during sleep.
    private static func isTranslated(_ address: String) -> Bool {
        var ip = in_addr()
        return inet_pton(AF_INET, address, &ip) == 1 && UInt32(bigEndian: ip.s_addr) >> 3 == 0xC000_0000 >> 3
    }

    /// True for a VPN and for a cable, also one to an iPhone. False if this Mac doesn't have that address any more.
    public static func isWithoutWiFi(connectionFrom address: String) -> Bool {
        let all = interfaces(with: address)
        return !all.isEmpty && !all.contains(where: wiFi.contains)
    }

    /// Usually just en0. A VPN over Wi-Fi has an interface of its own and isn't in here.
    static var wiFi: Set<String> {
        let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return Set(all.filter { SCNetworkInterfaceGetInterfaceType($0) == kSCNetworkInterfaceTypeIEEE80211 }.compactMap { SCNetworkInterfaceGetBSDName($0) as String? })
    }

    /// Whether the network hardware has the property that macOS itself looks for before it sleeps. A VPN has no
    /// hardware at all, and most network adapters can't do this.
    static func canKeep(_ interface: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, interface))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IORegistryEntrySearchCFProperty(service, kIOServicePlane, "mDNS_Keepalive" as CFString, nil,
                                               IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) != nil
    }

    /// False if macOS will drop every connection when the Mac sleeps, for example after `pmset tcpkeepalive 0`. macOS
    /// asks itself the same question then. The answer can be no for a moment while macOS has no connection to Apple.
    ///
    /// The function is in a public library but in none of its headers, so it is looked up at run time.
    /// Without it or its answer, this returns true.
    public static func isOn() -> Bool { isOn(asking: "IOPlatformCopyFeatureActive") }

    static func isOn(asking name: String) -> Bool {
        typealias Ask = @convention(c) (CFString, UnsafeMutablePointer<Unmanaged<CFTypeRef>?>) -> IOReturn
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)    // RTLD_DEFAULT
        guard let ask = dlsym(everywhere, name).map({ unsafeBitCast($0, to: Ask.self) }) else { return true }
        var answer: Unmanaged<CFTypeRef>?
        guard ask("TCPKeepAliveDuringSleep" as CFString, &answer) == kIOReturnSuccess, let answer else { return true }
        return answer.takeRetainedValue() as? Bool ?? true
    }

    /// The names of the network interfaces, like en0, that have this address.
    static func interfaces(with address: String) -> [String] {
        var wanted = in_addr(), wanted6 = in6_addr(), first: UnsafeMutablePointer<ifaddrs>?
        let isIPv4 = inet_pton(AF_INET, address, &wanted) == 1
        guard isIPv4 || inet_pton(AF_INET6, address, &wanted6) == 1, getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first) { $0?.pointee.ifa_next }.compactMap { entry in
            guard let entry = entry?.pointee, let own = entry.ifa_addr, Int32(own.pointee.sa_family) == (isIPv4 ? AF_INET : AF_INET6) else { return nil }
            let isIt = isIPv4 ? own.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr == wanted.s_addr }
                : own.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { memcmp(&$0.pointee.sin6_addr, &wanted6, 16) == 0 }
            return isIt ? String(cString: entry.ifa_name) : nil
        }
    }
}
