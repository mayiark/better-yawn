import Foundation

/// A file couldn't be saved because the disk is full. This has its own error, because restarting the Mac or
/// downloading Yawn again wouldn't help.
public struct DiskIsFull: LocalizedError, Equatable {
    public static let text = "Your disk is full. Make some space, then try again."
    public var errorDescription: String? { Self.text }
    public init() {}

    public static func caused(_ error: any Error) -> Bool {
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || error is DiskIsFull { return true }
        guard let code = (error as? POSIXError)?.code else { return false }
        return isReason(code.rawValue)
    }

    public static func isReason(_ number: Int32) -> Bool { [ENOSPC, EDQUOT].contains(number) }
}
