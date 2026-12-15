import XCTest
@testable import DiskCleanerKit

final class MCPTests: XCTestCase {
    var base: URL!
    var root: URL!
    var engine: DiskEngine!
    var server: MCPServer!
    var token: AccessToken!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("dck-mcp-" + UUID().uuidString)
        root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 300_000).write(to: root.appendingPathComponent("Downloads/installer.dmg"))
        try Data(repeating: 1, count: 100_000).write(to: root.appendingPathComponent("Downloads/archive.zip"))
        try Data(repeating: 1, count: 20_000).write(to: root.appendingPathComponent("readme.md"))

        engine = DiskEngine(auditLog: AuditLog(url: base.appendingPathComponent("log.jsonl")), validator: .standard(ownPaths: []))
        engine.trasher = { _ in
            XCTFail("the MCP server must never delete")
            return nil
        }
        token = try AccessToken.load(from: base.appendingPathComponent("mcp-token"))
        server = MCPServer(engine: engine, token: token, port: 0)
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: base)
    }

    private func post(_ object: Any, headers: [String: String] = [:]) -> HTTPServer.Response {
        var all = ["content-type": "application/json", "host": "127.0.0.1:47821", "authorization": "Bearer \(token.value)"]
        all.merge(headers) { _, new in new }
        let body = try! JSONSerialization.data(withJSONObject: object)
        return server.handle(HTTPServer.Request(method: "POST", path: "/mcp", headers: all, body: body))
    }

    private func rpc(_ method: String, _ params: [String: Any] = [:], id: Int = 1) throws -> [String: Any] {
        let response = post(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        XCTAssertEqual(response.status, 200)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(reply["id"] as? Int, id)
        return reply
    }

    /// Calls a tool and returns its decoded JSON output and whether it reported an error.
    private func call(_ name: String, _ arguments: [String: Any] = [:]) throws -> (output: [String: Any], text: String, isError: Bool) {
        let reply = try rpc("tools/call", ["name": name, "arguments": arguments])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        let isError = result["isError"] as? Bool ?? false
        let output = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        return (output, text, isError)
    }

    private func scan() throws {
        XCTAssertFalse(try call("start_scan", ["path": root.path]).isError)
        let status = try call("scan_status", ["wait_seconds": 20]).output
        XCTAssertEqual(status["state"] as? String, "ready")
    }

    func testHandshake() throws {
        let reply = try rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]])
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "disk-cleaner")

        let unknown = try rpc("initialize", ["protocolVersion": "1999-01-01"])
        XCTAssertEqual((unknown["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")

        XCTAssertEqual(post(["jsonrpc": "2.0", "method": "notifications/initialized"]).status, 202)
        XCTAssertNotNil(try rpc("ping")["result"])
        XCTAssertEqual(((try rpc("no/such/method"))["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testToolListIsWellFormed() throws {
        let tools = try XCTUnwrap((try rpc("tools/list")["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names), ["scan_status", "start_scan", "list_folder", "find_files", "summarize",
                                    "request_deletion", "list_staged", "unstage", "deletion_log", "show_in_app"])
        XCTAssertFalse(names.contains { $0.contains("trash") || $0 == "delete" }, "there is no direct deletion tool")
        for tool in tools {
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertFalse((tool["description"] as? String ?? "").isEmpty)
        }
    }

    func testRequestsFromWebPagesAreRefused() {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        XCTAssertEqual(post(message, headers: ["origin": "https://evil.example"]).status, 403)
        XCTAssertEqual(post(message, headers: ["host": "evil.example:47821"]).status, 403)
        XCTAssertEqual(post(message, headers: ["content-type": "text/plain"]).status, 415)
        XCTAssertEqual(post(message, headers: ["origin": "http://localhost:3000"]).status, 200)
        XCTAssertEqual(post(message, headers: ["host": "localhost:47821"]).status, 200)
        let get = server.handle(HTTPServer.Request(method: "GET", path: "/mcp", headers: ["host": "127.0.0.1"]))
        XCTAssertEqual(get.status, 405)
        XCTAssertEqual(server.handle(HTTPServer.Request(method: "POST", path: "/other", headers: [:])).status, 404)
    }

    func testRequestsWithoutTheTokenAreRefused() throws {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        let good = token.value
        let wrong = String(good.dropLast()) + (good.hasSuffix("0") ? "1" : "0")
        for header in ["", "Bearer", "Bearer ", good, "Basic \(good)", "Bearer \(wrong)", "Bearer \(good.dropLast())", "Bearer \(good)0", "Bearer \(good) x"] {
            let response = post(message, headers: ["authorization": header])
            XCTAssertEqual(response.status, 401, header)
            XCTAssertEqual(response.headers["WWW-Authenticate"], "Bearer")
            XCTAssertFalse(String(decoding: response.body, as: UTF8.self).contains(good))
        }
        let bare = HTTPServer.Request(method: "POST", path: "/mcp", headers: ["content-type": "application/json"], body: Data("{}".utf8))
        XCTAssertEqual(server.handle(bare).status, 401)
        XCTAssertEqual(post(message, headers: ["authorization": "bearer \(good)"]).status, 200)
        XCTAssertEqual(post(message, headers: ["origin": "https://evil.example"]).status, 403, "the token does not let web pages in")
    }

    func testToolsBeforeAnyScanExplainWhatToDo() throws {
        XCTAssertEqual(try call("scan_status").output["state"] as? String, "idle")
        let result = try call("list_folder")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("start_scan"))
        XCTAssertTrue(try call("start_scan", ["path": "/definitely/not/here"]).isError)
    }

    func testBrowseFindAndSummarize() throws {
        try scan()
        let top = try call("list_folder").output
        XCTAssertEqual(top["children_total"] as? Int, 2)
        let children = try XCTUnwrap(top["children"] as? [[String: Any]])
        XCTAssertEqual(children.first?["name"] as? String, "Downloads")
        XCTAssertEqual(children.first?["kind"] as? String, "folder")
        XCTAssertEqual(children.first?["files"] as? Int, 2)

        let found = try call("find_files", ["folder": root.path + "/Downloads", "extensions": ["dmg", "zip"], "min_size": "50KB"]).output
        XCTAssertEqual(found["total_matches"] as? Int, 2)
        let items = try XCTUnwrap(found["items"] as? [[String: Any]])
        XCTAssertTrue((items.first?["path"] as? String ?? "").hasSuffix("/Downloads/installer.dmg"))
        XCTAssertNotNil(items.first?["modified"])
        XCTAssertNotNil(items.first?["created"])

        let none = try call("find_files", ["modified_before": "1y"]).output
        XCTAssertEqual(none["total_matches"] as? Int, 0)
        XCTAssertTrue(try call("find_files", ["modified_before": "soon"]).isError)
        XCTAssertTrue(try call("find_files", ["sort_by": "colour"]).isError)

        let summary = try call("summarize", ["group_by": "extension"]).output
        let groups = try XCTUnwrap(summary["groups"] as? [[String: Any]])
        XCTAssertEqual(groups.first?["key"] as? String, "dmg")
        XCTAssertEqual(summary["total_matches"] as? Int, 3)
    }

    func testRequestDeletionOnlyStages() throws {
        try scan()
        let dmg = root.path + "/Downloads/installer.dmg"
        let result = try call("request_deletion", ["items": [
            ["path": dmg, "reason": "Installer for an app that is already installed"],
            ["path": "/System/Library", "reason": "should be refused"],
            ["path": root.path + "/nope"],
        ]]).output
        let rows = try XCTUnwrap(result["results"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["status"] as? String }, ["staged", "rejected", "rejected"])
        XCTAssertEqual(result["newly_staged"] as? Int, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dmg))

        let staged = try call("list_staged").output
        XCTAssertEqual(staged["count"] as? Int, 1)
        let item = try XCTUnwrap((staged["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["proposed_by"] as? String, "assistant")
        XCTAssertEqual(item["reason"] as? String, "Installer for an app that is already installed")

        let log = try XCTUnwrap(try call("deletion_log").output["entries"] as? [[String: Any]])
        XCTAssertEqual(log.map { $0["event"] as? String }, ["rejected", "rejected", "staged"])

        XCTAssertEqual((try call("unstage", ["paths": [dmg]]).output["removed"] as? [String])?.count, 1)
        XCTAssertEqual(try call("list_staged").output["count"] as? Int, 0)
        XCTAssertTrue(try call("request_deletion", ["items": []]).isError)
    }

    func testShowInAppEmitsAnEvent() throws {
        try scan()
        let expectation = expectation(description: "reveal")
        engine.onEvent = { event in
            if case .reveal(let path) = event, path.hasSuffix("/Downloads") { expectation.fulfill() }
        }
        XCTAssertFalse(try call("show_in_app", ["path": root.path + "/Downloads"]).isError)
        wait(for: [expectation], timeout: 2)
    }

    /// The same exchange over a real socket, including two requests on one connection.
    func testOverTheWire() throws {
        let ready = expectation(description: "listening")
        let portBox = PortBox()
        server.http.onStateChange = { state in
            if case .running(let port) = state {
                portBox.value = port
                ready.fulfill()
            }
        }
        server.start()
        wait(for: [ready], timeout: 5)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(portBox.value)/mcp"))

        func send(_ object: [String: Any], origin: String? = nil, authorized: Bool = true) throws -> (Int, Data) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if authorized { request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization") }
            if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            request.httpBody = try JSONSerialization.data(withJSONObject: object)
            let done = expectation(description: "response")
            var output: (Int, Data) = (0, Data())
            URLSession.shared.dataTask(with: request) { data, response, _ in
                output = ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data())
                done.fulfill()
            }.resume()
            wait(for: [done], timeout: 10)
            return output
        }

        let (status, data) = try send(["jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": "2025-03-26"]])
        XCTAssertEqual(status, 200)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(reply["id"] as? String, "a")
        XCTAssertEqual(try send(["jsonrpc": "2.0", "method": "notifications/initialized"]).0, 202)
        let (listStatus, listData) = try send(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        XCTAssertEqual(listStatus, 200)
        XCTAssertGreaterThan(listData.count, 2000)
        XCTAssertEqual(try send(["jsonrpc": "2.0", "id": 3, "method": "tools/list"], origin: "https://evil.example").0, 403)
        XCTAssertEqual(try send(["jsonrpc": "2.0", "id": 4, "method": "tools/list"], authorized: false).0, 401)
    }
}

private final class PortBox: @unchecked Sendable {
    var value: UInt16 = 0
}
