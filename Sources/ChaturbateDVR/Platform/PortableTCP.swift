#if !canImport(Network)
import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Tiny blocking TCP server used on platforms without Apple's Network framework
/// (Windows, Linux). The dashboard only needs one request/response per connection.
final class PortableConnection: @unchecked Sendable {
    #if os(Windows)
    typealias Handle = SOCKET
    #else
    typealias Handle = Int32
    #endif

    private let handle: Handle
    private let lock = NSLock()
    private var closed = false

    init(handle: Handle) { self.handle = handle }

    func receive(maximumLength: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: maximumLength)
        #if os(Windows)
        let n = buffer.withUnsafeMutableBytes { raw in
            recv(handle, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(maximumLength), 0)
        }
        #else
        let n = buffer.withUnsafeMutableBytes { raw in recv(handle, raw.baseAddress, maximumLength, 0) }
        #endif
        guard n > 0 else { return nil }
        return Data(buffer.prefix(Int(n)))
    }

    /// Writes the whole payload, then closes the socket (every response is `Connection: close`).
    func sendFinal(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                #if os(Windows)
                let n = send(handle, base.advanced(by: offset).assumingMemoryBound(to: CChar.self), Int32(data.count - offset), 0)
                #else
                let n = send(handle, base.advanced(by: offset), data.count - offset, Self.noSignal)
                #endif
                if n <= 0 { break }
                offset += Int(n)
            }
        }
        close()
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        #if os(Windows)
        shutdown(handle, SD_BOTH)
        closesocket(handle)
        #else
        shutdown(handle, Int32(SHUT_RDWR))
        Glibc.close(handle)
        #endif
    }

    #if !os(Windows)
    private static var noSignal: Int32 {
        #if canImport(Glibc)
        return Int32(MSG_NOSIGNAL)
        #else
        return 0
        #endif
    }
    #endif
}

final class PortableTCPServer: @unchecked Sendable {
    enum ServerError: Error { case socketFailed(String) }

    private var listenHandle: PortableConnection.Handle?
    private var acceptThread: Thread?
    private let lock = NSLock()
    private var running = false
    var onConnection: ((PortableConnection) -> Void)?

    /// Binds on all interfaces unless `loopbackOnly` is set.
    func start(port: UInt16, loopbackOnly: Bool = false) throws {
        stop()
        #if os(Windows)
        var wsa = WSADATA()
        guard WSAStartup(0x0202, &wsa) == 0 else { throw ServerError.socketFailed("WSAStartup failed") }
        let sock = socket(AF_INET, SOCK_STREAM, Int32(IPPROTO_TCP.rawValue))
        guard sock != SOCKET.max else { throw ServerError.socketFailed("socket() failed") }
        var addr = sockaddr_in()
        addr.sin_family = ADDRESS_FAMILY(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.S_un.S_addr = loopbackOnly ? UInt32(0x0100007F) : 0  // 127.0.0.1 in network byte order
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, Int32(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bindResult == 0, listen(sock, 64) == 0 else {
            closesocket(sock)
            throw ServerError.socketFailed("Port \(port) is unavailable (already in use?)")
        }
        #else
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard sock >= 0 else { throw ServerError.socketFailed("socket() failed") }
        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = loopbackOnly ? UInt32(0x0100007F) : 0  // 127.0.0.1 in network byte order
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bindResult == 0, listen(sock, 64) == 0 else {
            Glibc.close(sock)
            throw ServerError.socketFailed("Port \(port) is unavailable (already in use?)")
        }
        #endif

        lock.lock()
        listenHandle = sock
        running = true
        lock.unlock()

        let thread = Thread { [weak self] in self?.acceptLoop(listening: sock) }
        thread.name = "chaturbatedvr.webserver.accept"
        thread.start()
        acceptThread = thread
    }

    private func acceptLoop(listening: PortableConnection.Handle) {
        while true {
            lock.lock(); let alive = running; lock.unlock()
            guard alive else { return }
            #if os(Windows)
            let client = accept(listening, nil, nil)
            if client == SOCKET.max { if !isRunning { return }; continue }
            #else
            let client = accept(listening, nil, nil)
            if client < 0 { if !isRunning { return }; continue }
            #endif
            let connection = PortableConnection(handle: client)
            let handler = onConnection
            DispatchQueue.global(qos: .utility).async { handler?(connection) }
        }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    func stop() {
        lock.lock()
        running = false
        let handle = listenHandle
        listenHandle = nil
        lock.unlock()
        guard let handle else { return }
        #if os(Windows)
        closesocket(handle)
        #else
        shutdown(handle, Int32(SHUT_RDWR))
        Glibc.close(handle)
        #endif
        acceptThread = nil
    }
}
#endif
