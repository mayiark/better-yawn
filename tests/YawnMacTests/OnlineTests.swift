import SystemConfiguration
import Testing
@testable import YawnMac

@Test func onlyANetworkThatWorksRightNowCounts() {
    #expect(Online.isOn(.reachable) && Online.isOn([.reachable, .transientConnection]))
    #expect(!Online.isOn([]) && !Online.isOn([.reachable, .connectionRequired]))
}
