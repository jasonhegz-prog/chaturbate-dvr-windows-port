import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if os(Windows)
import WinSDK
#endif

/// OS integration that differs per platform: open a file/folder/URL, move to Recycle Bin / Trash.
enum PlatformServices {
    static func open(_ url: URL) {
        #if canImport(AppKit)
        NSWorkspace.shared.open(url)
        #elseif os(Windows)
        // ShellExecuteW handles folders (Explorer), files and http(s) links (default browser).
        let target = url.isFileURL ? url.path : url.absoluteString
        _ = target.withCString(encodedAs: UTF16.self) { file in
            "open".withCString(encodedAs: UTF16.self) { verb in
                ShellExecuteW(nil, verb, file, nil, nil, Int32(SW_SHOWNORMAL))
            }
        }
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
        process.arguments = [url.isFileURL ? url.path : url.absoluteString]
        try? process.run()
        #endif
    }

    /// Moves a file to the Recycle Bin (Windows) / Trash instead of deleting it permanently.
    static func moveToTrash(_ url: URL) throws {
        #if canImport(AppKit)
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        #elseif os(Windows)
        // SHFileOperationW needs a double-null terminated path list.
        var wide = Array(url.path.replacingOccurrences(of: "/", with: "\\").utf16)
        wide.append(0); wide.append(0)
        let status: Int32 = wide.withUnsafeMutableBufferPointer { buffer in
            var op = SHFILEOPSTRUCTW()
            op.wFunc = UINT(FO_DELETE)
            op.pFrom = UnsafePointer(buffer.baseAddress)
            op.fFlags = FILEOP_FLAGS(FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT)
            return SHFileOperationW(&op)
        }
        if status != 0 {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Recycle Bin operation failed (code \(status))"])
        }
        #else
        // No trash on this platform: keep the file safe in a sibling ".trash" folder.
        let trashDir = url.deletingLastPathComponent().appendingPathComponent(".trash")
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: trashDir.appendingPathComponent(url.lastPathComponent))
        #endif
    }
}
