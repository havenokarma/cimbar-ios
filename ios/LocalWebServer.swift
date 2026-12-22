import Foundation
import Network

/// Minimal read-only HTTP server bound to 127.0.0.1, serving a directory from
/// the app bundle. WKWebView needs an http(s) origin for WebAssembly fetch and
/// module workers; localhost is treated as a secure context by WebKit.
final class LocalWebServer {
    private let root: URL
    private let queue = DispatchQueue(label: "org.cimbar.webserver")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(directory: URL) {
        self.root = directory.standardizedFileURL
    }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let p = listener.port, p.rawValue != 0 {
                    self?.port = p.rawValue
                }
            case .failed(let err):
                NSLog("LocalWebServer failed: \(err)")
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    /// Wait until the listener is ready; returns the port or 0 on timeout.
    func waitForPort(timeout: TimeInterval = 4.0) -> UInt16 {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if port != 0 { return port }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return port
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { connection.cancel(); return }
            var buf = buffer
            if let data = data { buf.append(data) }
            let terminator = Data("\r\n\r\n".utf8)
            if let r = buf.range(of: terminator) {
                let headerData = buf.subdata(in: buf.startIndex..<r.lowerBound)
                let header = String(data: headerData, encoding: .utf8) ?? ""
                self.respond(on: connection, header: header)
            } else if error != nil || isComplete || buf.count > 256 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buf)
            }
        }
    }

    private func respond(on connection: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ").map(String.init)
        guard parts.count >= 2 else {
            send(connection, status: "400 Bad Request", contentType: "text/plain", body: Data())
            return
        }
        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            send(connection, status: "405 Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }
        var path = parts[1]
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        path = path.removingPercentEncoding ?? path
        if path == "/" || path.isEmpty { path = "/index.html" }
        if !path.hasPrefix("/") { path = "/" + path }

        let rel = String(path.dropFirst())
        let target = root.appendingPathComponent(rel).standardizedFileURL
        // path traversal guard
        guard target.path.hasPrefix(root.path + "/") || target.path == root.path else {
            send(connection, status: "403 Forbidden", contentType: "text/plain", body: Data())
            return
        }
        guard let fileData = try? Data(contentsOf: target) else {
            send(connection, status: "404 Not Found", contentType: "text/plain", body: Data())
            return
        }
        let body = (method == "HEAD") ? Data() : fileData
        send(connection, status: "200 OK", contentType: Self.mime(target.pathExtension), body: body,
             contentLength: fileData.count)
    }

    private func send(_ connection: NWConnection, status: String, contentType: String, body: Data,
                      contentLength: Int? = nil) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(contentLength ?? body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Connection: close\r\n\r\n"
        var resp = Data(head.utf8)
        resp.append(body)
        connection.send(content: resp, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "wasm": return "application/wasm"
        case "json": return "application/json"
        case "css": return "text/css; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        default: return "application/octet-stream"
        }
    }
}
