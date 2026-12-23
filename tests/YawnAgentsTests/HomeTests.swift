import Foundation
import Testing
@testable import YawnAgents

/// See tests/TestHome.
@Test func theRealHomeFolderIsOutOfReach() {
    let real = String(cString: getpwuid(getuid()).pointee.pw_dir) + "/", usual = AgentPaths.standard()
    for folder in [usual.claude, usual.codex, usual.yawn, usual.home!, .homeDirectory, .applicationSupportDirectory] {
        #expect(!(folder.path + "/").hasPrefix(real) && FileManager.default.fileExists(atPath: usual.home!.path))
    }
}
