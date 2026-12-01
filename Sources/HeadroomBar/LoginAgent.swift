import Foundation
import ServiceManagement

/// Keeps Headroom running: starts it at login and restarts it within seconds if it crashes
/// (but not after a normal Quit), so a paused job is never left frozen.
///
/// Uses a classic per-user launch agent file. Apple's newer SMAppService remembers the app's exact
/// code signature and refuses to start an updated build until its records catch up, which made
/// updates unreliable.
enum LoginAgent {
    static let label = "dev.headroom.agent"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func install() throws {
        removeOldRegistration()
        let executable = Bundle.main.executablePath ?? "/Applications/Headroom.app/Contents/MacOS/Headroom"
        let spec: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
        ]
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: spec, format: .xml, options: 0).write(to: plist)
        launchctl("bootout", "gui/\(getuid())/\(label)")
        launchctl("bootstrap", "gui/\(getuid())", plist.path)
    }

    /// Stops the running copy (which releases any waiting jobs as it exits) and removes the agent.
    static func uninstall() {
        removeOldRegistration()
        launchctl("bootout", "gui/\(getuid())/\(label)")
        try? FileManager.default.removeItem(at: plist)
    }

    /// Earlier builds registered through SMAppService; clear that so there's never a second copy.
    private static func removeOldRegistration() {
        try? SMAppService.agent(plistName: "\(label).plist").unregister()
    }

    @discardableResult
    private static func launchctl(_ args: String...) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
}
