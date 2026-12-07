#if os(Windows)
import Foundation
import WinSDK

/// Native Windows integration: an app-style window (Edge/Chrome in `--app` mode, no tabs or address bar)
/// and a notification-area icon with Open / Recordings folder / Quit.
enum WindowsShell {
    private static let cmdOpen: UINT_PTR = 1001
    private static let cmdFolder: UINT_PTR = 1002
    private static let cmdQuit: UINT_PTR = 1003
    private static let trayMessage = UINT(WM_USER + 1)

    nonisolated(unsafe) fileprivate static var currentURL = ""
    nonisolated(unsafe) fileprivate static var quitHandler: (@Sendable () async -> Void)?
    nonisolated(unsafe) fileprivate static var folderHandler: (@Sendable () -> Void)?
    nonisolated(unsafe) private static var appProcess: Process?
    nonisolated(unsafe) private static var trayThread: Thread?

    static func start(url: String, onQuit: @escaping @Sendable () async -> Void, openRecordings: @escaping @Sendable () -> Void) {
        currentURL = url
        quitHandler = onQuit
        folderHandler = openRecordings

        let thread = Thread { runTray() }
        thread.name = "chaturbatedvr.tray"
        thread.start()
        trayThread = thread

        // Give the web server a moment to bind before the window loads the page.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { openWindow(url: url) }
    }

    // MARK: - App window

    static func openWindow(url: String) {
        // If our window is already open, just focus it.
        if let process = appProcess, process.isRunning {
            focusExistingWindow()
            return
        }
        guard let browser = locateBrowser() else {
            PlatformServices.open(URL(string: url)!)
            return
        }
        let appData = ProcessInfo.processInfo.environment["LOCALAPPDATA"]
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        let profile = URL(fileURLWithPath: appData).appendingPathComponent("ChaturbateDVR").appendingPathComponent("WindowProfile").path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: browser)
        process.arguments = [
            "--app=\(url)",
            "--user-data-dir=\(profile)",
            "--window-size=1320,860",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-features=Translate,msEdgeSidebarV2",
        ]
        do {
            try process.run()
            appProcess = process
        } catch {
            PlatformServices.open(URL(string: url)!)
        }
    }

    private static func focusExistingWindow() {
        // Best effort: find a top-level window whose title starts with our page title.
        let title = "Chaturbate DVR"
        title.withCString(encodedAs: UTF16.self) { wide in
            if let hwnd = FindWindowW(nil, wide) {
                ShowWindow(hwnd, SW_RESTORE)
                SetForegroundWindow(hwnd)
            }
        }
    }

    private static func locateBrowser() -> String? {
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        for base in [env["ProgramFiles(x86)"], env["ProgramFiles"], env["LOCALAPPDATA"]].compactMap({ $0 }) {
            candidates.append("\(base)\\Microsoft\\Edge\\Application\\msedge.exe")
        }
        for base in [env["ProgramFiles"], env["ProgramFiles(x86)"], env["LOCALAPPDATA"]].compactMap({ $0 }) {
            candidates.append("\(base)\\Google\\Chrome\\Application\\chrome.exe")
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    // MARK: - Notification-area icon

    private static func wide(_ string: String) -> [UInt16] { Array(string.utf16) + [0] }

    private static func runTray() {
        let className = wide("ChaturbateDVRTrayWindow")
        let hInstance = GetModuleHandleW(nil)

        let hwnd: HWND? = className.withUnsafeBufferPointer { classPtr in
            var wc = WNDCLASSW()
            wc.lpfnWndProc = { hwnd, message, wParam, lParam in
                WindowsShell.handle(hwnd, message, wParam, lParam)
            }
            wc.hInstance = hInstance
            wc.lpszClassName = classPtr.baseAddress
            RegisterClassW(&wc)
            return CreateWindowExW(0, classPtr.baseAddress, classPtr.baseAddress, 0, 0, 0, 0, 0, nil, nil, hInstance, nil)
        }
        guard let hwnd else { return }

        var nid = NOTIFYICONDATAW()
        nid.cbSize = DWORD(MemoryLayout<NOTIFYICONDATAW>.size)
        nid.hWnd = hwnd
        nid.uID = 1
        nid.uFlags = UINT(NIF_ICON | NIF_MESSAGE | NIF_TIP)
        nid.uCallbackMessage = trayMessage
        nid.hIcon = loadIcon()
        let tip = wide("Chaturbate DVR")
        withUnsafeMutableBytes(of: &nid.szTip) { raw in
            let buffer = raw.bindMemory(to: UInt16.self)
            for (i, ch) in tip.prefix(buffer.count - 1).enumerated() { buffer[i] = ch }
        }
        Shell_NotifyIconW(DWORD(NIM_ADD), &nid)

        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
        Shell_NotifyIconW(DWORD(NIM_DELETE), &nid)
    }

    private static func loadIcon() -> HICON? {
        // Prefer the icon shipped next to the executable; fall back to the stock application icon.
        if let exe = Bundle.main.executablePath {
            let icoPath = URL(fileURLWithPath: exe).deletingLastPathComponent().appendingPathComponent("ChaturbateDVR.ico").path
            let handle = wide(icoPath).withUnsafeBufferPointer {
                LoadImageW(nil, $0.baseAddress, UINT(IMAGE_ICON), 0, 0, UINT(LR_LOADFROMFILE | LR_DEFAULTSIZE))
            }
            if let handle { return unsafeBitCast(handle, to: HICON.self) }
        }
        return LoadIconW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))
    }

    fileprivate static func handle(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        if message == trayMessage {
            let event = UINT(lParam & 0xFFFF)
            if event == UINT(WM_LBUTTONUP) || event == UINT(WM_LBUTTONDBLCLK) {
                let url = currentURL
                DispatchQueue.global().async { openWindow(url: url) }
            } else if event == UINT(WM_RBUTTONUP) || event == UINT(WM_CONTEXTMENU) {
                showMenu(hwnd)
            }
            return 0
        }
        if message == UINT(WM_COMMAND) {
            switch UINT_PTR(wParam & 0xFFFF) {
            case cmdOpen:
                let url = currentURL
                DispatchQueue.global().async { openWindow(url: url) }
            case cmdFolder:
                folderHandler?()
            case cmdQuit:
                let handler = quitHandler
                Task { await handler?() }
            default:
                break
            }
            return 0
        }
        return DefWindowProcW(hwnd, message, wParam, lParam)
    }

    private static func showMenu(_ hwnd: HWND?) {
        guard let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        wide("Open Chaturbate DVR").withUnsafeBufferPointer { _ = AppendMenuW(menu, UINT(MF_STRING), cmdOpen, $0.baseAddress) }
        wide("Open recordings folder").withUnsafeBufferPointer { _ = AppendMenuW(menu, UINT(MF_STRING), cmdFolder, $0.baseAddress) }
        _ = AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        wide("Quit").withUnsafeBufferPointer { _ = AppendMenuW(menu, UINT(MF_STRING), cmdQuit, $0.baseAddress) }

        var point = POINT()
        GetCursorPos(&point)
        SetForegroundWindow(hwnd)
        // The chosen item arrives as WM_COMMAND in `handle` (no TPM_RETURNCMD: BOOL maps to Swift Bool here).
        _ = TrackPopupMenu(menu, UINT(TPM_RIGHTBUTTON | TPM_BOTTOMALIGN), point.x, point.y, 0, hwnd, nil)
        PostMessageW(hwnd, UINT(WM_NULL), 0, 0)
    }
}
#endif
