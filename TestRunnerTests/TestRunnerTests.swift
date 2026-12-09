import XCTest

class TestRunnerTests: XCTestCase {
    private var server: ModuleTestServer!
    private var runtimeUnitTestsExpectation: XCTestExpectation!
    private var reportDeliveryFailureReason: String?

    // Most recent spec reported by the in-app Jasmine progress beacon (see the
    // /progress handler below). When the suite hangs and never POSTs results,
    // this names the spec that was running when the JS thread stalled.
    private let progressLock = NSLock()
    private var lastSpecSeen = "(no spec reported yet)"

    // Requests received per target (PATH_INFO plus query), readable back by
    // specs through /esm/request-stats.json so a spec can prove a module was
    // fetched exactly once — no retry, no synchronous-fallback round trip.
    // Only ever touched on the server's serial connection queue.
    private var requestCounts = [String: Int]()
    // The cache-related request headers of the latest request per target,
    // reported alongside its count.
    private var lastRequestHeaders = [String: [String: String]]()

    override func setUpWithError() throws {
        continueAfterFailure = false

        // Standalone (not via self.expectation(...)) so we can drive it through
        // XCTWaiter alongside the crash watchdog without tripping the
        // XCTestCase "must waitForExpectations" rule.
        runtimeUnitTestsExpectation = XCTestExpectation(description: "Jasmine tests")

        self.server = try ModuleTestServer {
            (
                environ: [String: Any],
                startResponse: @escaping ((String, [(String, String)]) -> Void),
                sendBody: @escaping ((Data) -> Void)
            ) in
            let method = (environ["REQUEST_METHOD"] as? String) ?? ""
            let path = (environ["PATH_INFO"] as? String) ?? "/"
            let query = (environ["QUERY_STRING"] as? String) ?? ""

            func jsStringLiteral(_ s: String) -> String {
                return s
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: "\\n")
                    .replacingOccurrences(of: "\r", with: "\\r")
                    .replacingOccurrences(of: "\u{0}", with: "\\u0000")
            }

            // Progress beacon from the in-app Jasmine reporter (fire-and-forget):
            // records the spec currently running so a hang/timeout can report
            // where the JS suite stalled, even though no JUnit report is POSTed.
            if method == "GET" && path == "/progress" {
                if let specParam = query
                    .split(separator: "&")
                    .first(where: { $0.hasPrefix("spec=") }) {
                    let raw = String(specParam.dropFirst("spec=".count))
                    let decoded = raw.removingPercentEncoding ?? raw
                    self.progressLock.lock()
                    self.lastSpecSeen = decoded
                    self.progressLock.unlock()
                }
                startResponse("204 No Content", [])
                sendBody(Data())
                return
            }

            // Download target for the NSURLSession download-task spec, which
            // needs a 200 response without depending on an external host.
            if method == "GET" && path == "/download/photo.jpg" {
                startResponse("200 OK", [("Content-Type", "image/jpeg")])
                sendBody(Data(repeating: 0xFF, count: 16 * 1024))
                return
            }

            // Serve tiny ESM modules for runtime HTTP loader tests.
            if method == "GET" {
                let requestHeaders = (environ["HTTP_HEADERS"] as? [String: String]) ?? [:]
                if path.hasPrefix("/esm/") && path != "/esm/request-stats.json" {
                    let target = query.isEmpty ? path : "\(path)?\(query)"
                    self.requestCounts[target] = (self.requestCounts[target] ?? 0) + 1
                    self.lastRequestHeaders[target] = requestHeaders.filter {
                        ["cache-control", "pragma", "if-none-match"].contains($0.key)
                    }
                }

                if path == "/esm/request-stats.json" {
                    // `target` is the percent-encoded request target to count.
                    var wanted = ""
                    if let pair = query
                        .split(separator: "&")
                        .first(where: { $0.hasPrefix("target=") }),
                       let decoded = String(pair.dropFirst("target=".count))
                        .removingPercentEncoding {
                        wanted = decoded
                    }
                    let seen = self.lastRequestHeaders[wanted] ?? [:]
                    let headersJson = seen.keys.sorted().map {
                        "\"\($0)\":\"\(jsStringLiteral(seen[$0] ?? ""))\""
                    }.joined(separator: ",")
                    let body = "{\"target\":\"\(jsStringLiteral(wanted))\"," +
                               "\"count\":\(self.requestCounts[wanted] ?? 0)," +
                               "\"headers\":{\(headersJson)}}"
                    startResponse("200 OK", [("Content-Type", "application/json; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── Slow-transform routes (fetch-budget coverage) ──
                // Simulate a dev server answering a cold module transform in
                // `delayMs` — the 5–9s real-world latency that used to expire
                // mid-flight under the flat 5s request timeout. The parent
                // re-exports the child so a spec covers a transitive HTTP
                // edge the graph walk discovers after the slow fetch lands.
                if path.hasPrefix("/esm/slow/") {
                    var delayMs = path == "/esm/slow/child.mjs" ? 0 : 7000
                    var key = "slow"
                    for pair in query.split(separator: "&") {
                        if pair.hasPrefix("delayMs="),
                           let v = Int(pair.dropFirst("delayMs=".count)) {
                            delayMs = v
                        } else if pair.hasPrefix("k=") {
                            key = String(pair.dropFirst(2))
                        }
                    }
                    let body: String
                    if path == "/esm/slow/parent.mjs" {
                        body = "export { value } from \"./child.mjs?from=\(key)\";\n" +
                               "export const parent = \"\(key)\";\n"
                    } else {
                        body = "export const value = 42; export const name = \"\(key)\";\n"
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + Double(delayMs) / 1000.0
                    ) {
                        startResponse("200 OK",
                                      [("Content-Type", "application/javascript; charset=utf-8")])
                        sendBody(body.data(using: .utf8) ?? Data())
                    }
                    return
                }

                if path == "/esm/query.mjs" || path == "/ns/m/query.mjs" {
                    let nowMs = Int(Date().timeIntervalSince1970 * 1000.0)
                    let body = """
                    export const path = \"\(jsStringLiteral(path))\";
                    export const query = \"\(jsStringLiteral(query))\";
                    export const evaluatedAt = \(nowMs);
                    export default { path, query, evaluatedAt };
                    """
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── Specifier resolution from an HTTP importer ──
                // `…/importer.mjs` exports `load(spec)`, an import() issued
                // from its own URL; `…/static.mjs` statically imports the
                // specifier in its `spec` param; any other path answers with
                // the request target it was reached at and its import.meta.url.
                if path.hasPrefix("/esm/resolve/") {
                    let body: String
                    if path.hasSuffix("/importer.mjs") {
                        body = "export function load(spec) { return import(spec); }\n"
                    } else if path.hasSuffix("/static.mjs") {
                        var spec = ""
                        if let pair = query.split(separator: "&").first(where: { $0.hasPrefix("spec=") }),
                           let decoded = String(pair.dropFirst("spec=".count)).removingPercentEncoding {
                            spec = decoded
                        }
                        body = "export * as dep from \"\(jsStringLiteral(spec))\";\n"
                    } else {
                        body = "export const path = \"\(jsStringLiteral(path))\";\n" +
                               "export const query = \"\(jsStringLiteral(query))\";\n" +
                               "export const url = import.meta.url;\n"
                    }
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // Reports the import.meta of a module whose URL may carry a
                // query, as dev servers' module endpoints do.
                if path.hasPrefix("/esm/meta/") {
                    let body = "export const hasDirname = \"dirname\" in import.meta;\n" +
                               "export const dirname = import.meta.dirname;\n" +
                               "export const url = import.meta.url;\n"
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── Workers created by an HTTP module ──
                // `…/spawner.mjs` constructs the Worker itself, so the module
                // is the innermost frame at construction; any other path is a
                // worker entry that posts back the path it was served from.
                if path.hasPrefix("/esm/worker/") {
                    let body: String
                    if path.hasSuffix("/spawner.mjs") {
                        body = "export function spawn(spec) { return new Worker(spec); }\n" +
                               "export function spawnUrl(spec) {\n" +
                               "  return new Worker(new URL(spec, import.meta.url));\n" +
                               "}\n"
                    } else {
                        body = "postMessage({ source: \"http\", path: \"\(jsStringLiteral(path))\" });\n"
                    }
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // A served ES module whose `load(spec)` calls the global require.
                if path == "/esm/global-require.mjs" {
                    let body = "export function load(spec) { return require(spec); }\n"
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── MIME-gate routes ──────────────────────────────
                if path == "/esm/html-fallback.mjs" {
                    // The SPA-fallback shape: an unknown path answered with the
                    // index document, 200 OK. The module loader must reject it
                    // on MIME rather than hand HTML to the JS parser.
                    let body = "<!doctype html>\n<html><body>index</body></html>\n"
                    startResponse("200 OK", [("Content-Type", "text/html; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                if path == "/esm/data.json" {
                    let body = "{\"kind\":\"json-module\",\"n\":41}"
                    startResponse("200 OK", [("Content-Type", "application/json; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                if path == "/esm/bad.json" {
                    // Valid JavaScript, invalid JSON.
                    let body = "{\"kind\":\"json-module\",}"
                    startResponse("200 OK", [("Content-Type", "application/json; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                if path == "/esm/empty.mjs" {
                    // A type-only module: zero runtime code, valid JS MIME.
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(Data())
                    return
                }

                if path == "/esm/no-mime.mjs" {
                    // Deliberately no Content-Type header.
                    startResponse("200 OK", [])
                    sendBody("export const ok = true;\n".data(using: .utf8) ?? Data())
                    return
                }

                if path == "/esm/graph-leaf.mjs" {
                    // Leaf of a mixed local->local->http graph. The `k` param
                    // gives each importer its own module identity (the query is
                    // part of the key when no canonicalization vocabulary is
                    // configured), so two specs can use one route.
                    var key = "x"
                    if let pair = query.split(separator: "&").first(where: { $0.hasPrefix("k=") }) {
                        key = String(pair.dropFirst(2))
                    }
                    let body = """
                    const bucket = "__nsMixedOrder" + "\(key)";
                    (globalThis[bucket] = globalThis[bucket] || []).push("leaf");
                    export const name = "\(key)";
                    """
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                if path == "/esm/revision.mjs" {
                    // Each request of a target gets a new body: its ordinal.
                    let target = query.isEmpty ? path : "\(path)?\(query)"
                    let body = "export const revision = \(self.requestCounts[target] ?? 0);\n"
                    startResponse("200 OK", [
                        ("Content-Type", "application/javascript; charset=utf-8"),
                        ("Cache-Control", "no-cache"),
                    ])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── HTTP-cache routes ──
                // `/esm/cache/<name>.mjs` counts its evaluations per request
                // target in globalThis.__nsCacheEvaluations. `cache` sets the
                // Cache-Control: `immutable` (a year, immutable) or `no-cache`
                // (the default).
                if path.hasPrefix("/esm/cache/") {
                    let target = query.isEmpty ? path : "\(path)?\(query)"
                    let immutable = query.split(separator: "&").contains("cache=immutable")
                    let body = """
                    const evaluations = globalThis.__nsCacheEvaluations || (globalThis.__nsCacheEvaluations = {});
                    evaluations["\(jsStringLiteral(target))"] = (evaluations["\(jsStringLiteral(target))"] || 0) + 1;
                    export const target = "\(jsStringLiteral(target))";

                    """
                    startResponse("200 OK", [
                        ("Content-Type", "application/javascript; charset=utf-8"),
                        ("Cache-Control", immutable ? "max-age=31536000, immutable" : "no-cache"),
                    ])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── Clear-Site-Data routes ──
                // `/esm/csd/carrier.mjs` is cacheable for an hour and sends
                // `Clear-Site-Data: <directives>` on the first request of its
                // target only, so a later request tells a network response
                // (no header) from a cache replay of the first one.
                // `/esm/csd/revalidate.mjs` answers a request carrying its
                // ETag with a 304 that sends `Clear-Site-Data: "cache"`.
                if path.hasPrefix("/esm/csd/") {
                    let target = query.isEmpty ? path : "\(path)?\(query)"
                    var directives = ""
                    for pair in query.split(separator: "&") where pair.hasPrefix("directives=") {
                        let raw = String(pair.dropFirst("directives=".count))
                        directives = raw.removingPercentEncoding ?? raw
                    }
                    let javascript = ("Content-Type", "application/javascript; charset=utf-8")
                    if path == "/esm/csd/revalidate.mjs" {
                        if requestHeaders["if-none-match"] == "\"v1\"" {
                            startResponse("304 Not Modified", [
                                ("ETag", "\"v1\""),
                                ("Cache-Control", "no-cache"),
                                ("Clear-Site-Data", "\"cache\""),
                            ])
                            sendBody(Data())
                            return
                        }
                        startResponse("200 OK", [
                            javascript, ("ETag", "\"v1\""), ("Cache-Control", "no-cache"),
                        ])
                        sendBody(Data("export const revalidated = true;\n".utf8))
                        return
                    }
                    var headers = [javascript, ("Cache-Control", "max-age=3600")]
                    if self.requestCounts[target] == 1 && !directives.isEmpty {
                        headers.append(("Clear-Site-Data", directives))
                    }
                    startResponse("200 OK", headers)
                    sendBody(Data("export const carrier = true;\n".utf8))
                    return
                }

                // ── Synchronous-fallback routes ──
                // `…/entry.mjs` statically imports `dep-a.mjs` and `dep-b.mjs`,
                // and `dep-a.mjs` imports `dep-a2.mjs`. `dep-a.mjs` and
                // `dep-b.mjs` answer their first request with 503 and later ones
                // with the module, so the graph walk's fetch fails and the
                // resolver's synchronous fallback fetches them. The walk never
                // sees `dep-a2.mjs`, so the fallback fetches it too, first time
                // round. `cache` sets the 200's Cache-Control; `csd=1` adds
                // `Clear-Site-Data: "cache"` to `dep-b.mjs`'s 200.
                if path.hasPrefix("/esm/fallback/") {
                    var cacheControl = "no-cache"
                    for pair in query.split(separator: "&") where pair.hasPrefix("cache=") {
                        if pair.dropFirst("cache=".count) == "immutable" {
                            cacheControl = "max-age=31536000, immutable"
                        }
                    }
                    let name = path.dropFirst("/esm/fallback/".count)
                    let target = query.isEmpty ? path : "\(path)?\(query)"
                    if (name == "dep-a.mjs" || name == "dep-b.mjs") &&
                        self.requestCounts[target] == 1 {
                        startResponse("503 Service Unavailable", [
                            ("Content-Type", "text/plain; charset=utf-8"),
                            ("Cache-Control", "no-store"),
                        ])
                        sendBody(Data("try again".utf8))
                        return
                    }
                    let q = query.isEmpty ? "" : "?\(query)"
                    let body: String
                    switch name {
                    case "entry.mjs":
                        body = "export { a } from \"./dep-a.mjs\(q)\";\n" +
                               "export { b } from \"./dep-b.mjs\(q)\";\n"
                    case "dep-a.mjs":
                        body = "export { a2 } from \"./dep-a2.mjs\(q)\";\n" +
                               "export const a = \"a\";\n"
                    default:
                        let id = name.replacingOccurrences(of: "dep-", with: "")
                            .replacingOccurrences(of: ".mjs", with: "")
                        body = "export const \(id) = \"\(id)\";\n"
                    }
                    var headers = [
                        ("Content-Type", "application/javascript; charset=utf-8"),
                        ("Cache-Control", cacheControl),
                    ]
                    if name == "dep-b.mjs" && query.split(separator: "&").contains("csd=1") {
                        headers.append(("Clear-Site-Data", "\"cache\""))
                    }
                    startResponse("200 OK", headers)
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                if path == "/esm/syntax-error.mjs" {
                    // Deliberately unparseable: pins that the loader surfaces
                    // V8's real compile error instead of a generic failure.
                    let body = "export const ok = ;\n"
                    startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                    sendBody(body.data(using: .utf8) ?? Data())
                    return
                }

                // ── Generated modules of a requested size ──────────
                // /esm/big.mjs: `lines` real declarations whose evaluation
                // folds into `total`, so a value depends on the whole body.
                //   k        module id (also the evaluation counter's key)
                //   unicode  1 adds non-ASCII string literals (strs/first/last)
                //   error    1 ends the body with a syntax error at line lines+3
                //   nest     appends an array literal nested `nest` deep
                //   delayMs  answers after a delay
                // /esm/big-parent.mjs?k=…&child=<encoded big.mjs query>
                // statically imports that big.mjs and re-exports it as `child`.
                if path == "/esm/big.mjs" || path == "/esm/big-parent.mjs" {
                    var params = [String: String]()
                    for pair in query.split(separator: "&") {
                        let kv = pair.split(separator: "=", maxSplits: 1)
                        let value = kv.count > 1 ? String(kv[1]) : ""
                        params[String(kv[0])] = value.removingPercentEncoding ?? value
                    }
                    let key = String((params["k"] ?? "x").filter { $0.isLetter || $0.isNumber || $0 == "-" })
                    let delayMs = Int(params["delayMs"] ?? "") ?? 0
                    var body = ""
                    if path == "/esm/big-parent.mjs" {
                        let child = (params["child"] ?? "").replacingOccurrences(of: "\"", with: "")
                        body = "export * as child from \"./big.mjs?\(child)\";\n" +
                               "export const parent = \"\(key)\";\n"
                    } else {
                        let lines = Int(params["lines"] ?? "") ?? 0
                        let unicode = params["unicode"] == "1"
                        body.reserveCapacity(lines * 96 + 256)
                        body += "let acc = 0;\nconst strs = [];\n"
                        for i in 0..<lines {
                            body += "function f\(i)(x) { return (x * 3 + \(i)) % 1000; } acc += f\(i)(\(i));"
                            if unicode {
                                body += " strs.push(\"café 日本語 😀 \(i)\");"
                            }
                            body += "\n"
                        }
                        if let depth = Int(params["nest"] ?? ""), depth > 0 {
                            body += "export const deep = " + String(repeating: "[", count: depth) +
                                    String(repeating: "]", count: depth) + ";\n"
                        }
                        if params["error"] == "1" {
                            body += "export const broken = ;\n"
                        }
                        body += """
                        const evaluations = globalThis.__nsBigModuleEvaluations || (globalThis.__nsBigModuleEvaluations = {});
                        evaluations["\(key)"] = (evaluations["\(key)"] || 0) + 1;
                        export const id = "\(key)";
                        export const count = \(lines);
                        export const total = acc;
                        export const first = strs[0];
                        export const last = strs[strs.length - 1];
                        export const joinedLength = strs.join("").length;

                        """
                        body += "export const bytes = \(body.utf8.count);\n"
                    }
                    let data = body.data(using: .utf8) ?? Data()
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + Double(delayMs) / 1000.0
                    ) {
                        startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                        sendBody(data)
                    }
                    return
                }

                if path == "/esm/timeout.mjs" {
                    // Delay the response without blocking request handling.
                    // The loader still hits its client-side timeout when
                    // delayMs exceeds the request timeout (HttpEsmLoaderTests
                    // passes 12000 in release or 32000 in debug — the request
                    // budget is 5s and 30s respectively), and the server
                    // keeps serving other connections meanwhile.
                    var delayMs = 12000
                    if let pair = query
                        .split(separator: "&")
                        .first(where: { $0.hasPrefix("delayMs=") }),
                       let v = Int(pair.split(separator: "=").last ?? "") {
                        delayMs = v
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + Double(delayMs) / 1000.0
                    ) {
                        let nowMs = Int(Date().timeIntervalSince1970 * 1000.0)
                        let body = "export const evaluatedAt = \(nowMs); export default { evaluatedAt };"
                        startResponse("200 OK", [("Content-Type", "application/javascript; charset=utf-8")])
                        sendBody(body.data(using: .utf8) ?? Data())
                    }
                    return
                }

                startResponse("404 Not Found", [("Content-Type", "text/plain; charset=utf-8")])
                sendBody(Data("Not Found".utf8))
                return
            }

            // Collect the Jasmine JUnit report — or the delivery-failure
            // sentinel (/junit_report/delivery_failed) the app POSTs when it
            // exhausted its report retries, whose payload is a human-readable
            // reason instead of junit XML.
            if method == "POST" && path.hasPrefix("/junit_report") {
                let isDeliveryFailure = path.hasSuffix("/delivery_failed")
                var buffer = Data()
                let input = environ["swsgi.input"] as! ModuleTestServerInput
                var finished = false
                input { data in
                    buffer.append(data)
                    if data.isEmpty && !finished {
                        finished = true

                        if isDeliveryFailure {
                            self.reportDeliveryFailureReason = String(data: buffer, encoding: .utf8) ?? "unknown"
                        } else {
                            let report = XCTAttachment(uniformTypeIdentifier: "junit.xml", name: "junit.xml", payload: buffer, userInfo: nil)
                            report.lifetime = .keepAlways
                            self.add(report)
                        }

                        startResponse("204 No Content", [])
                        sendBody(Data())
                        self.runtimeUnitTestsExpectation.fulfill()
                    }
                }
                return
            }

            startResponse("404 Not Found", [("Content-Type", "text/plain; charset=utf-8")])
            sendBody(Data("Not Found".utf8))
        }

        try server.start()
        print("ModuleTestServer listening on 127.0.0.1:\(server.port)")
    }

    override func tearDown() {
        server?.stop()
    }

    func testRuntime() {
        // Headroom for CI: some specs (HttpEsmLoaderTests, RemoteModuleSecurityTests)
        // perform live network I/O against intentionally-unreachable/slow hosts
        // (e.g. 192.0.2.1 timeout-test, esm.sh). Each can burn up to NSURLSession's
        // ~60s request timeout, so under slower CI networks the full suite can run
        // past a 300s budget and never POST results -> false timeout. 600s avoids
        // that while still failing fast on a genuine hang.
        let jasmineTestsTimeout: TimeInterval = 600

        let app = XCUIApplication()
        app.launchEnvironment["REPORT_BASEURL"] = "http://127.0.0.1:\(server.port)/junit_report"
        // The app's report retries and delivery_failed sentinel count from its
        // launch, which precedes the wait below — keep a margin so delivery
        // gives up (and the sentinel lands) before our timeout fires.
        app.launchEnvironment["REPORT_DEADLINE_SECONDS"] = String(Int(jasmineTestsTimeout) - 60)
        app.launch()

        // Watchdog: if the runtime crashes (e.g. EXC_BAD_ACCESS) it never
        // POSTs results, and a plain `wait(for:)` would sit out the full
        // timeout. Fulfill the same expectation from the watchdog when the
        // app process leaves the running state, and track the crash via a
        // flag so we can still distinguish the two outcomes after the wait.
        var didCrash = false
        let crashWatchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            if app.state == .notRunning {
                didCrash = true
                self.runtimeUnitTestsExpectation.fulfill()
            }
        }
        // The XCUITest run loop spins in default mode during wait(for:); add
        // the timer to common modes too in case anything switches it.
        RunLoop.main.add(crashWatchdog, forMode: .common)

        let result = XCTWaiter().wait(
            for: [runtimeUnitTestsExpectation],
            timeout: jasmineTestsTimeout
        )
        crashWatchdog.invalidate()

        switch result {
        case .completed:
            if didCrash {
                XCTFail("TestRunner exited before reporting Jasmine results (the runtime CRASHED). Check the 'test-diagnostics' artifact (DiagnosticReports/TestRunner-*.ips) for the native stack.")
            } else if let reason = reportDeliveryFailureReason {
                XCTFail("TestRunner finished the Jasmine suite but could not deliver the junit report: \(reason)")
            }
            return
        case .timedOut:
            progressLock.lock()
            let lastSpec = lastSpecSeen
            progressLock.unlock()
            XCTFail("Ran past \(Int(jasmineTestsTimeout))s with the \"Jasmine tests\" expectation unfulfilled while the app was STILL RUNNING -> the JS suite HUNG (deadlock or never-settled async); it did not crash. Last spec reported by the in-app beacon: \"\(lastSpec)\". Also see the 'test-diagnostics' artifact (simulator.logarchive).")
        default:
            XCTFail("Unexpected XCTWaiter result: \(result.rawValue)")
        }
    }
}
