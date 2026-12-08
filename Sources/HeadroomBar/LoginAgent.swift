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
        // launchd starts this exact path at every login. A copy run from a download, a build folder or a temporary
        // place macOS made for it (App Translocation) would leave launchd pointing at nothing.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let executable = Bundle.main.executablePath,
              executable.hasPrefix("/Applications/") || executable.hasPrefix(home + "/Applications/") else {
            throw NSError(domain: "Headroom", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "Move Headroom into your Applications folder, open it from there, then turn this on again."])
        }
        removeOldRegistration()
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
        // Right after a bootout, launchd often refuses with "Input/output error" while the old job winds down,
        // and Headroom then said it was running when it wasn't. Try for up to 5 seconds.
        for attempt in 0..<25 {
            if launchctl("bootstrap", "gui/\(getuid())", plist.path) == 0 { return }
            if attempt < 24 { usleep(200_000) }
        }
        throw NSError(domain: "Headroom", code: 1, userInfo: [NSLocalizedDescriptionKey: "launchd would not start Headroom. Try again in a moment."])
    }

    /// This copy is launchd's, so it is restarted if it crashes.
    static var startedByLaunchd: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label }

    /// Asks launchd to start its own copy now. True if it agreed.
    static func kickstart() -> Bool { launchctl("kickstart", "gui/\(getuid())/\(label)") == 0 }

    /// Stops the running copy (which releases any waiting jobs as it exits) and removes the agent.
    /// The file goes first: stopping launchd's copy may end this very process.
    static func uninstall() {
        removeOldRegistration()
        try? FileManager.default.removeItem(at: plist)
        launchctl("bootout", "gui/\(getuid())/\(label)")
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
