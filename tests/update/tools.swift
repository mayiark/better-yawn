import CoreGraphics
import CryptoKit
import Foundation

// tools key <file>   makes a throwaway key, writes its secret half to the file and prints the public half
// tools windows      counts the windows on screen that a failed update could cause, by who shows them. Takes no picture.

switch CommandLine.arguments.dropFirst().first {
case "key":
    let key = Curve25519.Signing.PrivateKey()
    try Data(key.rawRepresentation.base64EncodedString().utf8).write(to: URL(filePath: CommandLine.arguments[2]))
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "windows":
    let suspects = ["SecurityAgent", "CoreServicesUIAgent", "UserNotificationCenter", "Standin", "Updater", "Autoupdate"]
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    print(windows.filter { suspects.contains($0[kCGWindowOwnerName as String] as? String ?? "") }.count)
default: exit(2)
}
