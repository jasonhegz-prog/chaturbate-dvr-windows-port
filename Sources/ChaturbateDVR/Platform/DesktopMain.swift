#if !canImport(SwiftUI)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#endif

/// Entry point for Windows (and headless Linux): starts the recording engine, serves the control UI on
/// 127.0.0.1 and - on Windows - shows it in an app-style window with a notification-area icon.
@main
enum DesktopMain {
    @MainActor static var manager: ChannelManager?
    #if os(Windows)
    nonisolated(unsafe) private static var singleInstanceMutex: HANDLE?
    #endif

    static func main() {
        #if os(Windows)
        // One instance only: a second launch just brings up the UI of the running one.
        singleInstanceMutex = "Local\\ChaturbateDVR.SingleInstance".withCString(encodedAs: UTF16.self) { CreateMutexW(nil, true, $0) }
        if singleInstanceMutex != nil, GetLastError() == DWORD(ERROR_ALREADY_EXISTS) {
            let port = Self.readConfiguredPort()
            WindowsShell.openWindow(url: "http://127.0.0.1:\(port)/")
            return
        }
        #endif

        Task { @MainActor in
            let manager = ChannelManager.makeApplicationManager()
            Self.manager = manager
            // The desktop UI is served by the built-in web server; it is always on for this build.
            if !manager.appConfig.webServerEnabled {
                manager.appConfig.webServerEnabled = true
            }
            manager.saveAppConfig()
            let port = manager.appConfig.webServerPort
            let url = "http://127.0.0.1:\(port)/"
            await FileLogger.shared.log("[desktop] control UI at \(url)")

            #if os(Windows)
            WindowsShell.start(url: url, onQuit: { await Self.quit() }, openRecordings: {
                Task { @MainActor in
                    let root = manager.appConfig.getOutputPath()
                    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                    PlatformServices.open(URL(fileURLWithPath: root))
                }
            })
            #else
            print("Chaturbate DVR running. Open \(url) in a browser. Press Ctrl+C to stop.")
            #endif
        }

        #if !os(Windows)
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { Task { await Self.quit() } }
            source.resume()
            signalSources.append(source)
        }
        #endif

        dispatchMain()
    }

    #if !os(Windows)
    nonisolated(unsafe) private static var signalSources: [DispatchSourceSignal] = []
    #endif

    @MainActor static func quit() async {
        if let manager { await manager.shutdownForTermination() }
        exit(0)
    }

    /// Reads the saved web port without starting the engine (used by a second launch).
    static func readConfiguredPort() -> Int {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = appSupport.appendingPathComponent("ChaturbateDVR").appendingPathComponent("appconfig.json")
        if let data = try? Data(contentsOf: url),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let port = object["webServerPort"] as? Int, port > 0 {
            return port
        }
        return 8888
    }
}
#endif
