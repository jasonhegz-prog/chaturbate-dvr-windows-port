import Foundation

/// Finds the external `ffmpeg` / `ffprobe` tools.
/// macOS keeps the original well-known locations; Windows and Linux also look next to the app and on PATH.
enum ToolLocator {
    static func ffmpeg() -> String? { locate("ffmpeg") }
    static func ffprobe() -> String? { locate("ffprobe") }

    private static func locate(_ name: String) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []

        #if os(Windows)
        let exe = name + ".exe"
        // 1. Bundled next to the app, or in a "tools"/"ffmpeg\bin" sub folder.
        if let appDir = Bundle.main.executablePath.map({ URL(fileURLWithPath: $0).deletingLastPathComponent() }) {
            for sub in ["", "tools", "ffmpeg", "ffmpeg\\bin", "bin"] {
                candidates.append(sub.isEmpty ? appDir.appendingPathComponent(exe).path
                                              : appDir.appendingPathComponent(sub).appendingPathComponent(exe).path)
            }
        }
        // 2. Per-user installs (winget / scoop / chocolatey) and Program Files.
        let env = ProcessInfo.processInfo.environment
        if let local = env["LOCALAPPDATA"] {
            candidates.append("\(local)\\Microsoft\\WinGet\\Links\\\(exe)")
        }
        if let home = env["USERPROFILE"] {
            candidates.append("\(home)\\scoop\\shims\\\(exe)")
        }
        if let choco = env["ChocolateyInstall"] {
            candidates.append("\(choco)\\bin\\\(exe)")
        }
        for pf in [env["ProgramFiles"], env["ProgramFiles(x86)"]].compactMap({ $0 }) {
            candidates.append("\(pf)\\ffmpeg\\bin\\\(exe)")
        }
        candidates.append("C:\\ffmpeg\\bin\\\(exe)")
        #else
        candidates += [
            "/opt/homebrew/bin/\(name)",   // Apple Silicon Homebrew
            "/usr/local/bin/\(name)",      // Intel Homebrew / MacPorts
            "/usr/bin/\(name)",            // system install
        ]
        #endif

        if let hit = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return hit }

        #if !canImport(AVFoundation)
        // 3. PATH lookup (Windows/Linux).
        let separator: Character = {
            #if os(Windows)
            return ";"
            #else
            return ":"
            #endif
        }()
        let fileName: String = {
            #if os(Windows)
            return name + ".exe"
            #else
            return name
            #endif
        }()
        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ProcessInfo.processInfo.environment["Path"] ?? ""
        for dir in pathValue.split(separator: separator) where !dir.isEmpty {
            let full = URL(fileURLWithPath: String(dir)).appendingPathComponent(fileName).path
            if fm.isExecutableFile(atPath: full) { return full }
        }
        #endif
        return nil
    }
}

/// Synchronous helper for short-lived tool invocations (probing, thumbnails).
enum ToolRunner {
    struct Output { let status: Int32; let stdout: String }

    static func run(_ executable: String, _ arguments: [String]) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return Output(status: -1, stdout: "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: String(data: data, encoding: .utf8) ?? "")
    }
}

/// ffprobe-backed replacements for the AVFoundation media inspection used on macOS.
enum MediaProbe {
    static func durationSeconds(path: String) -> Double? {
        guard let probe = ToolLocator.ffprobe() else { return nil }
        let r = ToolRunner.run(probe, ["-v", "error", "-show_entries", "format=duration", "-of", "default=nokey=1:noprint_wrappers=1", path])
        guard r.status == 0, let value = Double(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite, value > 0 else { return nil }
        return value
    }

    /// 1 = has audio, 0 = none, -1 = unknown (matches the macOS implementation).
    static func audioPresence(path: String) -> Int {
        guard let probe = ToolLocator.ffprobe() else { return -1 }
        let r = ToolRunner.run(probe, ["-v", "error", "-select_streams", "a", "-show_entries", "stream=index", "-of", "csv=p=0", path])
        guard r.status == 0 else { return -1 }
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1
    }
}
