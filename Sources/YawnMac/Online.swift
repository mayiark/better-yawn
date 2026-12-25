import Foundation
import SystemConfiguration

/// Whether this Mac has a network that leads further than the next router. Sends nothing, so nothing has to be allowed. A
/// router without internet counts too.
public enum Online {
    public static func isOn() -> Bool {
        var anywhere = sockaddr_in()
        anywhere.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        anywhere.sin_family = sa_family_t(AF_INET)
        let route = withUnsafePointer(to: &anywhere) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { SCNetworkReachabilityCreateWithAddress(nil, $0) }
        }
        var flags = SCNetworkReachabilityFlags()
        guard let route, SCNetworkReachabilityGetFlags(route, &flags) else { return false }
        return isOn(flags)
    }

    /// A VPN that isn't connected yet is reachable too, but only after someone connects it.
    static func isOn(_ flags: SCNetworkReachabilityFlags) -> Bool { flags.contains(.reachable) && !flags.contains(.connectionRequired) }
}
