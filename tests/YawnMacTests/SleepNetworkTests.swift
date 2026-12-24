import Foundation
import Testing
@testable import YawnMac

/// Only looks. What this Mac has differs, so this checks what is true on every Mac.
@Test func aConnectionThatLeavesByNoHardwareIsNotKept() {
    #expect(SleepNetwork.interfaces(with: "127.0.0.1") == ["lo0"])
    for name in ["lo0", "utun0", "bridge0", "no such network", ""] { #expect(!SleepNetwork.canKeep(name), "\(name)") }
    for address in ["127.0.0.1", "192.0.2.1", "::1", ""] { #expect(!SleepNetwork.keeps(connectionFrom: address), "\(address)") }
}

/// On a network that only has IPv6, macOS sends what looks like IPv4 to its programs as IPv6. The Wi-Fi hardware can't do that.
@Test func anAddressThatOnlyThisMacKnowsIsNotKept() {
    func keeps(_ address: String) -> Bool { SleepNetwork.keeps(connectionFrom: address, on: ["en0"], canKeep: { $0 == "en0" }) }
    for address in ["192.0.0.1", "192.0.0.2", "192.0.0.7"] { #expect(!keeps(address), "\(address)") }
    for address in ["192.0.0.8", "192.0.1.2", "192.168.0.2", "172.20.10.2", "10.0.0.2"] { #expect(keeps(address), "\(address)") }
}

/// The words about a VPN or cable must not show up on Wi-Fi, and nothing is said about an address that is gone.
@Test func onlyAConnectionOutsideTheWiFiCountsAsOne() throws {
    #expect(SleepNetwork.isWithoutWiFi(connectionFrom: "127.0.0.1") && SleepNetwork.isWithoutWiFi(connectionFrom: "::1"))
    for address in ["192.0.2.1", "2001:db8::1", ""] { #expect(!SleepNetwork.isWithoutWiFi(connectionFrom: address), "\(address)") }
    var first: UnsafeMutablePointer<ifaddrs>?
    try #require(getifaddrs(&first) == 0)
    defer { freeifaddrs(first) }
    for entry in sequence(first: first!, next: { $0.pointee.ifa_next }) {
        guard let own = entry.pointee.ifa_addr, [AF_INET, AF_INET6].contains(Int32(own.pointee.sa_family)) else { continue }
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(own, socklen_t(own.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let address = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let name = String(cString: entry.pointee.ifa_name)
        guard !address.contains("%") else { continue }    // never leads to the internet
        #expect(SleepNetwork.interfaces(with: address).contains(name))
        #expect(SleepNetwork.isWithoutWiFi(connectionFrom: address) == !SleepNetwork.wiFi.contains(name), "on \(name)")
    }
    #expect(!SleepNetwork.wiFi.contains { $0.hasPrefix("utun") || $0 == "lo0" })
}

/// The names of the networks whose hardware macOS says can do it, found the other way round.
@Test func findsTheHardwareThatCanDoIt() throws {
    var all: io_iterator_t = 0
    try #require(IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IONetworkInterface"), &all) == 0)
    defer { IOObjectRelease(all) }
    while case let service = IOIteratorNext(all), service != 0 {
        defer { IOObjectRelease(service) }
        guard let name = IORegistryEntryCreateCFProperty(service, "BSD Name" as CFString, nil, 0)?.takeRetainedValue() as? String else { continue }
        var parent: io_registry_entry_t = 0, entry = service, isThere = false
        IOObjectRetain(entry)
        while !isThere {
            isThere = IORegistryEntryCreateCFProperty(entry, "mDNS_Keepalive" as CFString, nil, 0) != nil
            let next = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            guard next == 0 else { break }
            entry = parent
            if isThere { IOObjectRelease(entry) }
        }
        #expect(SleepNetwork.canKeep(name) == isThere, "\(name)")
    }
}

@Test func aMacOSThatCannotSayCountsAsOn() {
    #expect(SleepNetwork.isOn(asking: "NoSuchCallInMacOS"))
}
