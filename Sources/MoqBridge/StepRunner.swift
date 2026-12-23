import Foundation

extension StepArguments {
    /// `since`: the name of an earlier `moq.mark`, or Unix seconds on the server's clock.
    mutating func since(marks: [String: Double]) throws -> Double? {
        switch value("since") {
        case nil, .null:
            return nil
        case .number(let value) where value.isFinite:
            return value
        case .string(let text):
            if let mark = marks[text] {
                return mark
            }
            if let seconds = Double(text), seconds.isFinite {
                return seconds
            }
            let known = marks.keys.sorted()
            throw BridgeError.invalidArgument(
                name: "since",
                reason: "no moq.mark named '\(text)' in this run"
                    + (known.isEmpty ? "" : " (marks: \(known.joined(separator: ", ")))")
            )
        default:
            throw BridgeError.invalidArgument(name: "since", reason: "must be a mark name or a number")
        }
    }
}

/// Runs one `moq.*` step against the run's session. Request checks send moqserver's query
/// (`POST /_admin/requests/query`) with the same body the MoqClient call of the same name sends,
/// so a flow step and a generated test get the same verdict.
struct StepRunner {
    let client: AdminClient
    let session: String
    private(set) var marks: [String: Double]
    /// The server's capabilities, or `nil` to skip the check.
    let capabilities: Set<String>?

    static let pollInterval: Duration = .milliseconds(100)

    /// The capability each step relies on. `select_variant` needs `limited-overrides` only with
    /// `times`, so it is checked where that argument is read.
    static let requiredCapability: [String: String] = [
        "mark": "request-query",
        "assert_request": "request-query",
        "assert_no_rejected_requests": "request-query",
        "assert_all_requests_carry_session": "request-query",
        "assert_session_reached": "request-query",
        "assert_no_unmatched_requests": "request-query",
    ]

    init(
        client: AdminClient, session: String, marks: [String: Double] = [:],
        capabilities: Set<String>? = nil
    ) {
        self.client = client
        self.session = session
        self.marks = marks
        self.capabilities = capabilities
    }

    private func require(_ capability: String, for tool: String) throws {
        guard let capabilities, !capabilities.contains(capability) else {
            return
        }
        throw BridgeError.missingCapability(capability, step: tool)
    }

    mutating func run(tool: String, arguments: StepArguments) async throws -> ExtensionReply {
        var arguments = arguments
        if let capability = Self.requiredCapability[tool] {
            try require(capability, for: tool)
        }
        switch tool {
        case "activate_scenario":
            let name = try arguments.string("name")
            try arguments.finish()
            try await client.activateScenario(name, session: session)
            return ExtensionReply(
                ok: true, message: "Activated scenario \(name)", result: .object(["scenario": .string(name)]))

        case "select_variant":
            let endpoint = try EndpointRef(
                arguments.string("endpoint"), operation: arguments.optionalString("operation"))
            let variant = try arguments.string("variant")
            let times = try arguments.optionalInt("times", minimum: 1)
            try arguments.finish()
            if times != nil {
                try require("limited-overrides", for: tool)
            }
            try await client.selectVariant(variant, for: endpoint, times: times, session: session)
            var result: [String: JSONValue] = [
                "endpoint": .string(endpoint.key), "variant": .string(variant),
            ]
            if let times {
                result["times"] = .number(Double(times))
            }
            let scope = times.map { " for the next \($0) request(s)" } ?? ""
            return ExtensionReply(
                ok: true, message: "\(endpoint.key) → \(variant)\(scope)", result: .object(result))

        case "reset_variant":
            let endpoint = try EndpointRef(
                arguments.string("endpoint"), operation: arguments.optionalString("operation"))
            try arguments.finish()
            try await client.resetVariant(for: endpoint, session: session)
            return ExtensionReply(
                ok: true,
                message: "\(endpoint.key) back to normal selection",
                result: .object(["endpoint": .string(endpoint.key)])
            )

        case "mark":
            let name = try arguments.string("name")
            try arguments.finish()
            let timestamp = try await client.mark(session: session)
            marks[name] = timestamp
            return ExtensionReply(
                ok: true,
                message: "Marked \(name)",
                result: .object(["name": .string(name), "timestamp": .number(timestamp)])
            )

        case "assert_request":
            // Without an endpoint the check covers every request of the session, as the
            // clients' assertRequest does.
            let endpoint = try arguments.optionalString("endpoint")
            let times = try arguments.optionalInt("times", minimum: 0)
            let headers = try Self.headerPredicates(arguments.array("headers"))
            let parameters = try Self.queryPredicates(arguments.array("query"))
            let body = try BodyCondition.parse(arguments.array("body"))
            let distinct = try RequestKey.parse(arguments.array("distinct"), argument: "distinct")
            let increasing = try RequestKey.parse(arguments.array("increasing"), argument: "increasing")
            let claims = try arguments.stringMap("claims")
            let since = try arguments.since(marks: marks)
            let timeout = try arguments.optionalInt("timeout_ms", minimum: 0) ?? 0
            try arguments.finish()
            if !parameters.isEmpty {
                try require("request-query-parameters", for: tool)
            }
            if !body.isEmpty {
                try require("request-body-predicates", for: tool)
            }
            if !distinct.isEmpty {
                try require("request-query-distinct", for: tool)
            }
            if !increasing.isEmpty {
                try require("request-query-increasing", for: tool)
            }
            var query: [String: JSONValue] = [:]
            query["endpoint"] = endpoint.map(JSONValue.string)
            query["since"] = since.map(JSONValue.number)
            query["headers"] = headers.isEmpty ? nil : .array(headers)
            query["query"] = parameters.isEmpty ? nil : .array(parameters)
            query["body"] = body.isEmpty ? nil : .array(body.map(\.wire))
            query["distinct"] = distinct.isEmpty ? nil : .array(distinct.map(\.wire))
            query["increasing"] = increasing.isEmpty ? nil : .array(increasing.map(\.wire))
            query["claims"] = claims.isEmpty ? nil : .object(claims.mapValues(JSONValue.string))
            query["times"] = times.map { .number(Double($0)) }
            return try await verdict(of: .object(query), timeout: .milliseconds(timeout))

        case "assert_no_rejected_requests":
            let since = try arguments.since(marks: marks)
            try arguments.finish()
            var query: [String: JSONValue] = ["rejected": .bool(true), "times": .number(0)]
            query["since"] = since.map(JSONValue.number)
            return try await verdict(of: .object(query), timeout: .zero)

        case "assert_all_requests_carry_session":
            let claims = try arguments.stringMap("claims")
            let includeUnattributed = try arguments.optionalBool("include_unattributed") ?? false
            let since = try arguments.since(marks: marks)
            try arguments.finish()
            var query: [String: JSONValue] = ["times": .number(0), "scope": .string("sessionless")]
            query["since"] = since.map(JSONValue.number)
            query["claims"] = claims.isEmpty ? nil : .object(claims.mapValues(JSONValue.string))
            query["includeUnattributed"] = includeUnattributed ? .bool(true) : nil
            return try await verdict(of: .object(query), timeout: .zero)

        case "assert_session_reached":
            let timeout = try arguments.optionalInt("timeout_ms", minimum: 0) ?? 0
            try arguments.finish()
            var reply = try await verdict(of: .object([:]), timeout: .milliseconds(timeout))
            if reply.ok == true {
                reply.message = "The app reached session \(session)"
            } else {
                reply.message =
                    "No request reached session \(session) within \(timeout) ms. The app may have launched without the session key and be calling its real backend."
            }
            return reply

        case "assert_no_unmatched_requests":
            try arguments.finish()
            return try await verdict(of: .object(["unmatched": .bool(true), "times": .number(0)]), timeout: .zero)

        default:
            throw BridgeError.invalidArgument(name: "tool", reason: "moq.\(tool) is not a step of this build")
        }
    }

    /// Polls the query until it passes or `timeout` runs out, like MoqClient's `timeout`. A failed
    /// `distinct` or `increasing` comparison ends it at once, as in the clients: recorded requests
    /// never change, so waiting can't fix it.
    private func verdict(of query: JSONValue, timeout: Duration) async throws -> ExtensionReply {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            let verdict = try await client.query(query, session: session)
            let remaining = deadline - clock.now
            if verdict.ok || verdict.comparisonFailed || remaining <= .zero {
                return ExtensionReply(
                    ok: verdict.ok,
                    message: verdict.message ?? (verdict.ok ? "Request check passed" : "Request check failed"),
                    result: verdict.result
                )
            }
            try await Task.sleep(for: min(Self.pollInterval, remaining))
        }
    }

    /// Flow query-parameter expectations, one predicate per item like MoqClient's
    /// `MoqQueryExpectation`: `{name, present: true|false}`, `{name, equals}` or
    /// `{name, fingerprint_of}`. Names are case-sensitive.
    static func queryPredicates(_ items: [JSONValue]) throws -> [JSONValue] {
        try items.enumerated().map { index, item in
            let label = "query[\(index)]"
            guard case .object(let fields) = item, case .string(let name) = fields["name"], !name.isEmpty
            else {
                throw BridgeError.invalidArgument(name: label, reason: "needs a non-empty name")
            }
            let predicates = fields.filter { $0.key != "name" }
            guard predicates.count == 1, let (key, value) = predicates.first else {
                throw BridgeError.invalidArgument(
                    name: label, reason: "needs exactly one of present, equals, fingerprint_of")
            }
            switch (key, value) {
            case ("present", .bool(let present)):
                return .object(["name": .string(name), "present": .bool(present)])
            case ("equals", .string(let expected)):
                return .object(["name": .string(name), "equals": .string(expected)])
            case ("fingerprint_of", .string(let credential)):
                return .object(["name": .string(name), "fingerprintOf": .string(credential)])
            default:
                throw BridgeError.invalidArgument(
                    name: "\(label).\(key)",
                    reason: "present takes true or false; equals and fingerprint_of take a string")
            }
        }
    }

    /// Flow header expectations, one predicate per item like MoqClient's `MoqHeaderExpectation`:
    /// `{name, present: true|false}`, `{name, scheme}`, `{name, fingerprint_of}` or `{name, equals}`.
    static func headerPredicates(_ items: [JSONValue]) throws -> [JSONValue] {
        try items.enumerated().map { index, item in
            let label = "headers[\(index)]"
            guard case .object(let fields) = item, case .string(let name) = fields["name"], !name.isEmpty
            else {
                throw BridgeError.invalidArgument(name: label, reason: "needs a non-empty name")
            }
            let predicates = fields.filter { $0.key != "name" }
            guard predicates.count == 1, let (key, value) = predicates.first else {
                throw BridgeError.invalidArgument(
                    name: label,
                    reason: "needs exactly one of present, scheme, fingerprint_of, equals")
            }
            switch (key, value) {
            case ("present", .bool(let present)):
                return .object(["name": .string(name), "present": .bool(present)])
            case ("scheme", .string(let scheme)):
                return .object(["name": .string(name), "scheme": .string(scheme)])
            case ("fingerprint_of", .string(let credential)):
                return .object(["name": .string(name), "fingerprintOf": .string(credential)])
            case ("equals", .string(let expected)):
                return .object(["name": .string(name), "equals": .string(expected)])
            default:
                throw BridgeError.invalidArgument(
                    name: "\(label).\(key)",
                    reason: "present takes true or false; scheme, fingerprint_of and equals take a string")
            }
        }
    }
}
