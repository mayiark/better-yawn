import Foundation
import Testing
@testable import YawnMac

/// Only looks. What this Mac has differs, so this checks what is true on every Mac.
@Test func aConnectionThatLeavesByNoHardwareIsNotKept() {
    #expect(SleepNetwork.interfaces(with: "127.0.0.1") == ["lo0"])
    for name in ["lo0", "utun0", "bridge0", "no such network", ""] { #expect(!SleepNetwork.canKeep(name), "\(name)") }
    for address in ["127.0.0.1", "192.0.2.1", "::1", ""] { #expect(!SleepNetwork.keeps(connectionFrom: address), "\(address)") }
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
