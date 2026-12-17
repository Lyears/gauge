import Foundation

/// Errors thrown while configuring the Gauge LaunchAgent.
public enum LaunchAgentError: LocalizedError, Equatable, Sendable {
    case executableNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let path):
            return "Executable not found at \(path). Move Gauge.app to /Applications first."
        }
    }
}

/// Manages the user LaunchAgent plist at `~/Library/LaunchAgents/com.abcdlsj.gauge.plist`.
public struct LaunchAgentManager: Sendable {
    public static let label = "com.abcdlsj.gauge"
    public static let defaultExecutablePath = "/Applications/Gauge.app/Contents/MacOS/Gauge"

    public let plistURL: URL
    public let executablePath: String

    public init(
        launchAgentsDirectory: URL? = nil,
        executablePath: String = LaunchAgentManager.defaultExecutablePath
    ) {
        let baseDir = launchAgentsDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("LaunchAgents", isDirectory: true)
        self.plistURL = baseDir.appendingPathComponent("\(Self.label).plist", isDirectory: false)
        self.executablePath = executablePath
    }

    /// Resolves the preferred executable path for the current runtime bundle.
    /// Prefers the active `.app` bundle unless it lives on a transient mount (`/Volumes/...`, `AppTranslocation`, or `/tmp`).
    public static func preferredExecutablePath(
        bundleURL: URL = Bundle.main.bundleURL,
        bundleExecutablePath: String? = Bundle.main.executablePath
    ) -> String {
        if bundleURL.pathExtension == "app",
           let path = bundleExecutablePath,
           !isTransientAppPath(path),
           FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return defaultExecutablePath
    }

    static func isTransientAppPath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/")
            || path.contains("/AppTranslocation/")
            || path.hasPrefix("/tmp/")
            || path.hasPrefix("/private/tmp/")
            || path.hasPrefix("/private/var/folders/")
    }

    /// Returns true if the LaunchAgent plist exists, matches `label`, has `RunAtLoad = true`,
    /// and points to an existing executable `executablePath`.
    public func isEnabled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: plistURL.path),
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any],
              let label = plist["Label"] as? String,
              label == Self.label,
              (plist["RunAtLoad"] as? Bool) == true,
              let args = plist["ProgramArguments"] as? [String],
              let targetPath = args.first,
              targetPath == executablePath,
              fm.isExecutableFile(atPath: targetPath) else {
            return false
        }
        return true
    }

    /// Writes or removes the LaunchAgent plist cleanly. Refuses to write a dangling plist if `executablePath` does not exist.
    public func setEnabled(_ enabled: Bool) throws {
        let fm = FileManager.default
        if enabled {
            guard fm.isExecutableFile(atPath: executablePath) else {
                throw LaunchAgentError.executableNotFound(executablePath)
            }

            let directory = plistURL.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)

            let payload: [String: Any] = [
                "Label": Self.label,
                "ProgramArguments": [executablePath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive",
            ]

            let data = try PropertyListSerialization.data(
                fromPropertyList: payload,
                format: .xml,
                options: 0
            )
            try data.write(to: plistURL, options: .atomic)
        } else if fm.fileExists(atPath: plistURL.path) {
            try fm.removeItem(at: plistURL)
        }
    }
}
