import ExtensionKit
import Foundation
import TelemetryKit
import Testing
import UitaKit

@Suite("Plugin and skills")
struct PluginManifestTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let plugin = root.appending(path: "plugins/ui-test-agent")
    static let writingSkill = plugin.appending(path: "skills/writing-ui-tests")
    static let agentPluginsSchema = "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"

    private func json(at url: URL) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url), options: [.fragmentsAllowed])
    }

    private func reportSchema() throws -> [String: Any] {
        try #require(json(at: Self.writingSkill.appending(path: "assets/report.schema.json")) as? [String: Any])
    }

    private func reportExample() throws -> [String: Any] {
        let text = try String(contentsOf: Self.writingSkill.appending(path: "references/report.md"), encoding: .utf8)
        let start = try #require(text.range(of: "```json\n"))
        let end = try #require(text.range(of: "\n```", range: start.upperBound..<text.endIndex))
        let fenced = Data(text[start.upperBound..<end.lowerBound].utf8)
        return try #require(JSONSerialization.jsonObject(with: fenced) as? [String: Any])
    }

    @Test("The portable and Claude manifests describe the same plugin, at the tools' version")
    func manifestsAgree() throws {
        let portable = try #require(json(at: Self.plugin.appending(path: "plugin.json")) as? [String: Any])
        let claude = try #require(json(at: Self.plugin.appending(path: ".claude-plugin/plugin.json")) as? [String: Any])
        #expect(portable["$schema"] as? String == Self.agentPluginsSchema)
        let portableKeys: Set<String> = [
            "$schema", "name", "version", "description", "author", "homepage", "repository", "license", "keywords",
            "extensions",
        ]
        #expect(Set(portable.keys).subtracting(portableKeys).isEmpty, "Agent Plugins 1.0.0 refuses any other key")
        for key in ["name", "version", "description", "homepage", "repository", "license"] {
            let value = try #require(portable[key] as? String, "the portable manifest has no \(key)")
            #expect(claude[key] as? String == value, "\(key) differs between the manifests")
        }
        let keywords = try #require(portable["keywords"] as? [String])
        #expect(claude["keywords"] as? [String] == keywords)
        let author = try #require(portable["author"] as? [String: String])
        #expect(claude["author"] as? [String: String] == author)
        #expect(portable["version"] as? String == ToolInfo.version)
        let name = try #require(portable["name"] as? String)
        #expect(name.wholeMatch(of: /[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?/) != nil)
        #expect(!name.contains("--") && !name.contains("..") && name.count <= 64)
    }

    @Test("Claude Code's and Codex's marketplaces both list the plugin at its folder")
    func marketplacesPointAtThePlugin() throws {
        let portable = try #require(json(at: Self.plugin.appending(path: "plugin.json")) as? [String: Any])
        let claudeMarket = try #require(
            json(at: Self.root.appending(path: ".claude-plugin/marketplace.json")) as? [String: Any])
        let claudeEntries = try #require(claudeMarket["plugins"] as? [[String: Any]])
        #expect(claudeEntries.count == 1)
        let claudeEntry = try #require(claudeEntries.first)
        #expect(claudeEntry["name"] as? String == portable["name"] as? String)
        #expect(claudeEntry["source"] as? String == "./plugins/ui-test-agent")
        let description = try #require(portable["description"] as? String)
        #expect(claudeEntry["description"] as? String == description)

        let codexMarket = try #require(
            json(at: Self.root.appending(path: ".agents/plugins/marketplace.json")) as? [String: Any])
        #expect(codexMarket["name"] as? String == claudeMarket["name"] as? String)
        let codexEntries = try #require(codexMarket["plugins"] as? [[String: Any]])
        #expect(codexEntries.count == 1)
        let codexEntry = try #require(codexEntries.first)
        #expect(codexEntry["name"] as? String == portable["name"] as? String)
        let source = try #require(codexEntry["source"] as? [String: String])
        #expect(source == ["source": "local", "path": "./plugins/ui-test-agent"])
        let policy = try #require(codexEntry["policy"] as? [String: String])
        #expect(policy == ["installation": "AVAILABLE", "authentication": "ON_INSTALL"])
        let category = try #require(codexEntry["category"] as? String)
        #expect(!category.isEmpty)
    }

    @Test("Every skill's frontmatter follows the Agent Skills spec, in a form strict YAML parsers load")
    func skillFrontmatter() throws {
        let skills = try FileManager.default.contentsOfDirectory(
            at: Self.plugin.appending(path: "skills"), includingPropertiesForKeys: nil
        ).filter { $0.hasDirectoryPath }
        #expect(skills.count == 3)
        let allowed: Set<String> = ["name", "description", "license", "compatibility", "metadata", "allowed-tools"]
        for skill in skills {
            let folder = skill.lastPathComponent
            let text = try String(contentsOf: skill.appending(path: "SKILL.md"), encoding: .utf8)
            let lines = text.components(separatedBy: "\n")
            #expect(lines.first == "---", "\(folder): SKILL.md must start with frontmatter")
            let end = try #require(lines.dropFirst().firstIndex(of: "---"), "\(folder): frontmatter has no end")
            var fields: [String: String] = [:]
            for line in lines[1..<end] {
                let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                #expect(
                    parts.count == 2 && !line.hasPrefix(" ") && parts[1].hasPrefix(" "),
                    "\(folder): \(line) is not one `key: value` per line")
                if parts.count == 2 {
                    #expect(fields[parts[0]] == nil, "\(folder): \(parts[0]) appears twice")
                    fields[parts[0]] = parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
            #expect(Set(fields.keys).subtracting(allowed).isEmpty, "\(folder): only \(allowed.sorted()) are allowed")
            #expect(fields["name"] == folder, "\(folder): name must match the folder")
            #expect(folder.count <= 64 && folder.wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil)
            for (key, limit) in [("description", 1024), ("compatibility", 500)] {
                guard let value = fields[key] else {
                    #expect(key != "description", "\(folder): description is required")
                    continue
                }
                #expect(value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\""), "\(folder): quote \(key)")
                let inner = value.dropFirst().dropLast()
                #expect(!inner.contains("\"") && !inner.contains("\\"), "\(folder): \(key) needs no escapes")
                #expect(!inner.isEmpty && inner.count <= limit, "\(folder): \(key) is 1 to \(limit) characters")
            }
            let lineCount = text.hasSuffix("\n") ? lines.count - 1 : lines.count
            #expect(lineCount < 500, "\(folder): keep SKILL.md under 500 lines")
        }
    }

    @Test("Every file a skill names under references/, assets/ or scripts/ exists")
    func skillReferencesExist() throws {
        let skills = try FileManager.default.contentsOfDirectory(
            at: Self.plugin.appending(path: "skills"), includingPropertiesForKeys: nil
        ).filter { $0.hasDirectoryPath }
        var named = 0
        for skill in skills {
            let documents = [skill.appending(path: "SKILL.md")] + ((try? FileManager.default.contentsOfDirectory(
                at: skill.appending(path: "references"), includingPropertiesForKeys: nil)) ?? [])
            for document in documents where document.pathExtension == "md" {
                let text = try String(contentsOf: document, encoding: .utf8)
                for match in text.matches(of: /(?:references|assets|scripts)\/[A-Za-z0-9._-]+\.[a-z]+/) {
                    named += 1
                    let path = String(match.output)
                    #expect(
                        FileManager.default.fileExists(atPath: skill.appending(path: path).path),
                        "\(skill.lastPathComponent)/\(document.lastPathComponent) names \(path), which doesn't exist")
                }
            }
        }
        #expect(named > 3)
    }

    private func validateReport(
        _ report: [String: Any], lint: [String: Any]? = nil, repeatSummary: [String: Any]? = nil,
        requireSummaries: Bool = false
    ) async throws -> Int32 {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func write(_ value: [String: Any], _ name: String) throws -> String {
            let file = directory.appending(path: name)
            try JSONSerialization.data(withJSONObject: value).write(to: file)
            return file.path
        }
        let script = Self.writingSkill.appending(path: "scripts/validate_report.py")
        var arguments = [script.path, try write(report, "report.json")]
        if requireSummaries { arguments.append("--require-summaries") }
        if let lint { arguments += ["--lint", try write(lint, "lint.json")] }
        if let repeatSummary { arguments += ["--repeat", try write(repeatSummary, "repeat.json")] }
        return try await ProcessRunner().run("python3", arguments, output: nil).status
    }

    private static func repeated(_ runs: Int, passed: Int, _ reasons: [[String: Any]] = []) -> [String: Any] {
        ["runs": runs, "passed": passed, "failure_reasons": reasons]
    }

    @Test("A failed repeat's reasons cover every failed run and match uita's outcomes")
    func failureReasons() async throws {
        var report = try reportExample()
        let flow = try #require(report["flow"] as? String)
        report["status"] = "failed"
        func status(_ reasons: [[String: Any]], outcomes: [[String: Any]]? = nil) async throws -> Int32 {
            report["repeat"] = Self.repeated(4, passed: 1, reasons)
            guard let outcomes else {
                return try await validateReport(report)
            }
            let runs = [["run": 1, "passed": true, "exitStatus": 0]] + outcomes
            return try await validateReport(
                report, repeatSummary: ["flow": flow, "runs": 4, "passed": 1, "outcomes": runs])
        }
        let assertion: [String: Any] = ["reason": "assertion", "runs": 2]
        let unexplained: [String: Any] = ["reason": NSNull(), "runs": 1]
        #expect(try await status([assertion, unexplained]) == 0)
        for wrong: [[String: Any]] in [
            [], [assertion], [assertion, assertion], [assertion, ["reason": "other", "runs": 1]],
            [assertion, unexplained, ["reason": "setup", "runs": 0]],
        ] {
            #expect(try await status(wrong) == 1)
        }
        let outcomes: [[String: Any]] = [
            ["run": 2, "passed": false, "exitStatus": 1, "failure": ["step": 2, "reason": "assertion"]],
            ["run": 3, "passed": false, "exitStatus": 1, "failure": ["step": 2, "reason": "assertion"]],
            ["run": 4, "passed": false, "exitStatus": 1],
        ]
        #expect(try await status([assertion, unexplained], outcomes: outcomes) == 0)
        #expect(try await status([assertion, ["reason": "setup", "runs": 1]], outcomes: outcomes) == 1)
    }

    @Test("The validator's and the schema's failure reasons are the list uita reports")
    func failureReasonLists() throws {
        let reasons = FailureReason.allCases.map(\.rawValue)
        let definitions = try #require(try reportSchema()["$defs"] as? [String: Any])
        let item = try #require(definitions["failure_reason"] as? [String: Any])
        let properties = try #require(item["properties"] as? [String: Any])
        let reason = try #require(properties["reason"] as? [String: Any])
        #expect((reason["enum"] as? [Any])?.compactMap { $0 as? String } == reasons)
        let script = try String(
            contentsOf: Self.writingSkill.appending(path: "scripts/validate_report.py"), encoding: .utf8)
        #expect(script.contains("REASONS = (" + reasons.map { "\"\($0)\"" }.joined(separator: ", ") + ")"))
    }

    @Test("The installed validator rejects false passes and inconsistent report fields")
    func reportVerdicts() async throws {
        let example = try reportExample()
        #expect(try await validateReport(example) == 0)
        for (key, value): (String, Any) in [
            ("lint", NSNull()), ("lint", ["errors": 1, "warnings": 0]), ("repeat", Self.repeated(1, passed: 1)),
            ("repeat", Self.repeated(14, passed: 13, [["reason": "assertion", "runs": 1]])),
            ("repeat", Self.repeated(2, passed: 3)), ("repeat", ["runs": 14, "passed": 14]), ("schema", 2),
            ("generated_test", NSNull()), ("platform", "android"), ("status", "blocked"),
            ("status", "failed"), ("schema", true), ("extra", "unexpected"),
        ] {
            var invalid = example
            invalid[key] = value
            #expect(try await validateReport(invalid) == 1)
        }
        var test = try #require(example["generated_test"] as? [String: Any])
        var report = example
        for run: Any in [NSNull(), ["devices": 0, "passed": 0], ["devices": 1, "passed": 1], ["devices": 2, "passed": 1]] {
            test["run"] = run
            report["generated_test"] = test
            #expect(try await validateReport(report) == 1)
        }
        var blocked = report
        blocked["status"] = "blocked"
        blocked["blocked_by"] = "A device went away"
        #expect(try await validateReport(blocked) == 1)
        report["status"] = "failed"
        #expect(try await validateReport(report) == 0)
        var edits = try #require(test["hand_edits"] as? [String: Any])
        var items = try #require(edits["items"] as? [[String: Any]])
        var deletion = try #require(items.first)
        deletion["expected"] = ""
        items[0] = deletion
        edits["items"] = items
        test["hand_edits"] = edits
        report["generated_test"] = test
        #expect(try await validateReport(report) == 0, "a hand edit that deletes a line has no expected code")
        deletion["evidence"] = " "
        items[0] = deletion
        edits["items"] = items
        test["hand_edits"] = edits
        report["generated_test"] = test
        #expect(try await validateReport(report) == 1)
        edits["items"] = []
        test["hand_edits"] = edits
        report["generated_test"] = test
        #expect(try await validateReport(report) == 1)
    }

    @Test("A caller can verify reported counts against the same flow's uita output")
    func reportSummaries() async throws {
        let report = try reportExample()
        let flow = try #require(report["flow"] as? String)
        let summary: [String: Any] = ["flow": flow, "runs": 14, "passed": 14]
        #expect(try await validateReport(report, lint: [flow: []], repeatSummary: summary) == 0)
        #expect(try await validateReport(report, lint: ["./" + flow: []]) == 0)
        #expect(try await validateReport(report, lint: [flow: [["severity": "warning"]]]) == 1)
        #expect(try await validateReport(report, repeatSummary: ["flow": flow, "runs": 14, "passed": 13]) == 1)
        #expect(try await validateReport(report, repeatSummary: ["flow": "other", "runs": 14, "passed": 14]) == 1)
    }

    @Test("Caller validation requires complete summaries and reconciles each repeat outcome")
    func callerEvidence() async throws {
        let report = try reportExample()
        let flow = try #require(report["flow"] as? String)
        let lint = [flow: [String]()]
        var summary: [String: Any] = ["flow": flow, "runs": 14, "passed": 14]
        #expect(try await validateReport(report, lint: lint, requireSummaries: true) == 1)
        #expect(try await validateReport(report, repeatSummary: summary, requireSummaries: true) == 1)
        func status() async throws -> Int32 {
            try await validateReport(report, lint: lint, repeatSummary: summary, requireSummaries: true)
        }
        #expect(try await status() == 1)
        var outcomes: [[String: Any]] = (1...14).map { ["run": $0, "passed": true, "exitStatus": 0] }
        summary["outcomes"] = outcomes
        #expect(try await status() == 0)
        summary["expectSystemDialog"] = true
        #expect(try await status() == 1)
        outcomes[1]["dismissedDialog"] = 1
        summary["outcomes"] = outcomes
        #expect(try await status() == 0)
        for change: [String: Any] in [
            ["run": 2], ["run": true], ["exitStatus": 1], ["exitStatus": 1, "passed": false],
        ] {
            outcomes[0] = ["run": 1, "passed": true, "exitStatus": 0].merging(change) { _, new in new }
            summary["outcomes"] = outcomes
            #expect(try await status() == 1)
        }
        outcomes[0] = ["run": 1, "passed": true, "exitStatus": 0, "failure": ["kind": "report_missing"]]
        summary["outcomes"] = outcomes
        #expect(try await status() == 1, "a passing run has no failure")
    }

    @Test("The report example in references/report.md is valid against assets/report.schema.json")
    func reportExampleIsValid() throws {
        let schema = try reportSchema()
        let check = SchemaSubsetCheck(defs: schema["$defs"] as? [String: Any] ?? [:])
        #expect(check.problems(try reportExample(), schema, at: "$") == [])
    }

    @Test("The report example's hand-edit counts are the sums of its items' occurrences")
    func handEditCountsAddUp() throws {
        let example = try reportExample()
        let generated = try #require(example["generated_test"] as? [String: Any])
        let handEdits = try #require(generated["hand_edits"] as? [String: Any])
        let counts = try #require(handEdits["counts"] as? [String: Int])
        let items = try #require(handEdits["items"] as? [[String: Any]])
        var sums: [String: Int] = counts.mapValues { _ in 0 }
        for item in items {
            let category = try #require(item["category"] as? String)
            sums[category, default: 0] += try #require(item["occurrences"] as? Int)
        }
        #expect(sums == counts)
    }

    @Test("A blocked report, with null wherever nothing ran, is valid")
    func blockedReportIsValid() async throws {
        let schema = try reportSchema()
        let check = SchemaSubsetCheck(defs: schema["$defs"] as? [String: Any] ?? [:])
        let blocked: [String: Any] = [
            "schema": 3, "status": "blocked", "case": "filter", "platform": "android", "backend": "real",
            "versions": ["amoo": NSNull(), "ui_test_agent": "0.1.0", "moqserver": NSNull()],
            "flow": NSNull(), "bundle_changes": [Any](), "lint": NSNull(), "repeat": NSNull(),
            "generated_test": NSNull(), "findings": [Any](), "blocked_by": "the app has no per-app config",
        ]
        #expect(check.problems(blocked, schema, at: "$") == [])

        #expect(try await validateReport(blocked) == 0)
        var noInput = blocked
        noInput["case"] = NSNull()
        noInput["platform"] = NSNull()
        noInput["backend"] = NSNull()
        noInput["blocked_by"] = "the input names no platform"
        #expect(check.problems(noInput, schema, at: "$") == [])
        #expect(try await validateReport(noInput) == 0)
    }

    @Test("A wrong report fails the check, so the check can fail")
    func wrongReportFails() throws {
        let schema = try reportSchema()
        let check = SchemaSubsetCheck(defs: schema["$defs"] as? [String: Any] ?? [:])
        var example = try reportExample()
        example["status"] = "skipped"
        example["extra"] = true
        example.removeValue(forKey: "blocked_by")
        let problems = check.problems(example, schema, at: "$")
        #expect(problems.contains("$.status: \"skipped\" is not one of the allowed values"))
        #expect(problems.contains("$: unexpected key extra"))
        #expect(problems.contains("$: missing key blocked_by"))

        var wrongFramework = try reportExample()
        var generated = try #require(wrongFramework["generated_test"] as? [String: Any])
        generated["framework"] = "uiautomator"
        wrongFramework["generated_test"] = generated
        #expect(check.problems(wrongFramework, schema, at: "$") == [
            "$.generated_test.framework: \"uiautomator\" is not one of the allowed values"
        ])
    }

    @Test("The report schema is in the subset strict structured outputs take")
    func reportSchemaIsStrict() throws {
        let schema = try reportSchema()
        var objects: [(String, [String: Any])] = []
        collectObjects(schema, at: "$", into: &objects)
        for (name, def) in schema["$defs"] as? [String: Any] ?? [:] {
            collectObjects(def, at: "$defs.\(name)", into: &objects)
        }
        #expect(objects.count > 5)
        for (path, object) in objects {
            let properties = Set((object["properties"] as? [String: Any] ?? [:]).keys)
            let required = Set(object["required"] as? [String] ?? [])
            #expect(object["additionalProperties"] as? Bool == false, "\(path) must set additionalProperties to false")
            #expect(required == properties, "\(path) must require every key it has")
        }
        #expect(SchemaSubsetCheck.types(of: schema) == ["object"])
    }

    @Test("The report schema uses only the keywords the check understands")
    func reportSchemaKeywords() throws {
        let schema = try reportSchema()
        var nodes: [(String, [String: Any])] = []
        collectNodes(schema, at: "$", into: &nodes)
        #expect(nodes.count > 30)
        for (path, node) in nodes {
            let unknown = Set(node.keys).subtracting(SchemaSubsetCheck.keywords)
            #expect(unknown.isEmpty, "\(path) uses \(unknown.sorted()), which the check ignores")
            if node["$ref"] != nil {
                #expect(
                    Set(node.keys).subtracting(["$ref", "description"]).isEmpty,
                    "\(path) has keywords beside $ref, which the check ignores")
            }
            if node["properties"] != nil {
                #expect(
                    SchemaSubsetCheck.types(of: node).contains("object"), "\(path) has properties but no object type")
            }
        }
    }

    private func collectNodes(_ schema: Any, at path: String, into nodes: inout [(String, [String: Any])]) {
        guard let schema = schema as? [String: Any] else { return }
        nodes.append((path, schema))
        for (key, value) in schema["properties"] as? [String: Any] ?? [:] {
            collectNodes(value, at: "\(path).\(key)", into: &nodes)
        }
        for (key, value) in schema["$defs"] as? [String: Any] ?? [:] {
            collectNodes(value, at: "\(path).$defs.\(key)", into: &nodes)
        }
        if let items = schema["items"] {
            collectNodes(items, at: "\(path)[]", into: &nodes)
        }
        for (index, branch) in (schema["anyOf"] as? [Any] ?? []).enumerated() {
            collectNodes(branch, at: "\(path)|\(index)", into: &nodes)
        }
    }

    private func collectObjects(_ schema: Any, at path: String, into objects: inout [(String, [String: Any])]) {
        guard let schema = schema as? [String: Any] else { return }
        if SchemaSubsetCheck.types(of: schema).contains("object") {
            objects.append((path, schema))
        }
        for (key, value) in schema["properties"] as? [String: Any] ?? [:] {
            collectObjects(value, at: "\(path).\(key)", into: &objects)
        }
        if let items = schema["items"] {
            collectObjects(items, at: "\(path)[]", into: &objects)
        }
        for (index, branch) in (schema["anyOf"] as? [Any] ?? []).enumerated() {
            collectObjects(branch, at: "\(path)|\(index)", into: &objects)
        }
    }
}

/// Checks a JSON value against the JSON Schema keywords the report schema uses: `$ref` into
/// `$defs`, `anyOf`, `type`, `enum`, `properties`, `required`, `additionalProperties: false` and
/// `items`. Anything else in a schema is ignored.
struct SchemaSubsetCheck {
    let defs: [String: Any]

    static let keywords: Set<String> = [
        "$defs", "$ref", "additionalProperties", "anyOf", "description", "enum", "items", "properties",
        "required", "type",
    ]

    static func types(of schema: [String: Any]) -> [String] {
        if let type = schema["type"] as? String { return [type] }
        return schema["type"] as? [String] ?? []
    }

    func problems(_ value: Any, _ schema: [String: Any], at path: String) -> [String] {
        if let ref = schema["$ref"] as? String {
            let name = String(ref.dropFirst("#/$defs/".count))
            guard ref.hasPrefix("#/$defs/"), let target = defs[name] as? [String: Any] else {
                return ["\(path): unresolved \(ref)"]
            }
            return problems(value, target, at: path)
        }
        if let branches = schema["anyOf"] as? [[String: Any]] {
            let results = branches.map { problems(value, $0, at: path) }
            if results.contains(where: \.isEmpty) { return [] }
            return results.min { $0.count < $1.count } ?? ["\(path): no branch of anyOf matches"]
        }
        let types = Self.types(of: schema)
        if !types.isEmpty, !types.contains(where: { matches(value, type: $0) }) {
            return ["\(path): expected \(types.joined(separator: " or "))"]
        }
        if let allowed = schema["enum"] as? [Any], !allowed.contains(where: { same($0, value) }) {
            return ["\(path): \(describe(value)) is not one of the allowed values"]
        }
        var found: [String] = []
        if let object = value as? [String: Any] {
            let properties = schema["properties"] as? [String: Any] ?? [:]
            for key in (schema["required"] as? [String] ?? []).sorted() where object[key] == nil {
                found.append("\(path): missing key \(key)")
            }
            if schema["additionalProperties"] as? Bool == false {
                for key in object.keys.sorted() where properties[key] == nil {
                    found.append("\(path): unexpected key \(key)")
                }
            }
            for key in object.keys.sorted() {
                if let property = properties[key] as? [String: Any], let member = object[key] {
                    found += problems(member, property, at: "\(path).\(key)")
                }
            }
        }
        if let array = value as? [Any], let items = schema["items"] as? [String: Any] {
            for (index, element) in array.enumerated() {
                found += problems(element, items, at: "\(path)[\(index)]")
            }
        }
        return found
    }

    private func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "null": return value is NSNull
        case "string": return value is String
        case "object": return value is [String: Any]
        case "array": return value is [Any]
        case "boolean": return isBoolean(value)
        case "integer":
            guard let number = value as? NSNumber, !isBoolean(value) else { return false }
            return number.doubleValue.rounded() == number.doubleValue
        case "number": return value is NSNumber && !isBoolean(value)
        default: return false
        }
    }

    private func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private func same(_ lhs: Any, _ rhs: Any) -> Bool {
        guard let lhs = lhs as? NSObject, let rhs = rhs as? NSObject else { return false }
        return lhs.isEqual(rhs) && isBoolean(lhs) == isBoolean(rhs)
    }

    private func describe(_ value: Any) -> String {
        if let string = value as? String { return "\"\(string)\"" }
        return "\(value)"
    }
}
