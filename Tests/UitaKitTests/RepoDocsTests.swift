import Foundation
import Testing

@Suite("Repo docs")
struct RepoDocsTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let skills = root.appending(path: "plugins/ui-test-agent/skills")

    /// Codex reads only the first 32 KiB of AGENTS.md; failing at this size leaves room to notice.
    static let agentsByteLimit = 28_000

    /// Backticked tokens with these prefixes are paths in this repo, so they must exist.
    static let repoPathPrefixes = ["Sources/", "Tests/", "plugins/", "examples/", "schemas/", ".github/"]

    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appending(path: path), encoding: .utf8)
    }

    private func docsFiles() throws -> [String] {
        let folder = Self.root.appending(path: "docs").path(percentEncoded: false)
        return try FileManager.default.contentsOfDirectory(atPath: folder)
            .filter { $0.hasSuffix(".md") }
            .sorted()
            .map { "docs/\($0)" }
    }

    private func links(in text: String) -> [String] {
        text.matches(of: /\]\(([^)\s]+)\)/).map { String($0.1) }
    }

    /// The file part of a link to this repo, or nil for a web link or an anchor on the same page.
    private func localTarget(_ link: String) -> String? {
        let external = ["http://", "https://", "mailto:", "#"]
        guard !external.contains(where: { link.hasPrefix($0) }) else { return nil }
        let path = link.split(separator: "#", maxSplits: 1).first.map(String.init) ?? link
        return path.isEmpty ? nil : path
    }

    /// Whether the file exists, spelled exactly so inside the repo: APFS ignores case, GitHub doesn't.
    private func exists(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let rootPath = Self.root.standardizedFileURL.path(percentEncoded: false)
        let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(base) else { return true }
        var folder = Self.root
        for component in path.dropFirst(base.count).split(separator: "/").map(String.init) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            guard names.contains(component) else { return false }
            folder.append(path: component)
        }
        return true
    }

    /// The paragraph that opens with "Restated in:", on one line, or nil when the file has none.
    private func restatedIn(_ text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: { $0.hasPrefix("Restated in:") }) else { return nil }
        let paragraph = lines[start...].prefix { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return paragraph.joined(separator: " ")
    }

    /// The markdown headings of a file, without a numbered heading's number; a `#` line in a code fence isn't one.
    private func headings(in text: String) -> Set<String> {
        var inFence = false
        var found: Set<String> = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            guard !inFence, let match = line.wholeMatch(of: /#+ (?:\d+\. )?(.+)/) else { continue }
            found.insert(String(match.1))
        }
        return found
    }

    @Test("AGENTS.md stays well inside the 32 KiB Codex reads")
    func agentsFitsCodex() throws {
        let size = try Data(contentsOf: Self.root.appending(path: "AGENTS.md")).count
        #expect(
            size <= Self.agentsByteLimit,
            "AGENTS.md is \(size) bytes; move reference detail into its piece's docs file")
    }

    @Test("CLAUDE.md imports AGENTS.md")
    func claudeImportsAgents() throws {
        let lines = try text("CLAUDE.md").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains("@AGENTS.md"))
    }

    @Test("Every relative link in AGENTS.md, the README and docs/ resolves")
    func linksResolve() throws {
        for file in try ["AGENTS.md", "README.md"] + docsFiles() {
            let folder = Self.root.appending(path: file).deletingLastPathComponent()
            for link in try links(in: text(file)) {
                guard let target = localTarget(link) else { continue }
                #expect(exists(folder.appending(path: target)), "\(file) links to \(link), which doesn't exist")
            }
        }
    }

    @Test("AGENTS.md's Pieces links every docs file")
    func piecesLinkEveryDoc() throws {
        let agents = try text("AGENTS.md")
        let start = try #require(agents.range(of: "\n## Pieces\n"))
        let rest = agents[start.upperBound...]
        let end = rest.range(of: "\n## ")?.lowerBound ?? rest.endIndex
        let linked = Set(links(in: String(rest[..<end])).compactMap(localTarget))
        let docs = try docsFiles()
        #expect(!docs.isEmpty)
        for doc in docs {
            #expect(linked.contains(doc), "\(doc) isn't linked from AGENTS.md's Pieces")
        }
    }

    @Test("A skill's links stay inside its own folder, since a skill is installed without this repo")
    func skillLinksStayInside() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.skills.path(percentEncoded: false))
        for name in names where !name.hasPrefix(".") {
            let folder = Self.skills.appending(path: name).standardizedFileURL
            let folderPath = folder.path(percentEncoded: false)
            let prefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
            let walker = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
            for case let file as URL in walker where file.pathExtension == "md" {
                for link in try links(in: String(contentsOf: file, encoding: .utf8)) {
                    guard let target = localTarget(link) else { continue }
                    let resolved = file.deletingLastPathComponent().appending(path: target).standardizedFileURL
                    #expect(
                        resolved.path(percentEncoded: false).hasPrefix(prefix),
                        "\(name)/\(file.lastPathComponent) links outside the skill: \(link)")
                    #expect(exists(resolved), "\(name)/\(file.lastPathComponent) links to \(link), which doesn't exist")
                }
            }
        }
    }

    @Test("Each docs file names the skill and README sections that restate it, and they exist")
    func restatedInPointsAtRealSections() throws {
        let skillNames = try FileManager.default.contentsOfDirectory(atPath: Self.skills.path(percentEncoded: false))
            .filter { !$0.hasPrefix(".") }
        for doc in try docsFiles() {
            let paragraph = try #require(try restatedIn(text(doc)), "\(doc) has no \"Restated in:\" line")
            var sources: [String] = []
            for match in paragraph.matches(of: /`([a-z]+(?:-[a-z]+)+)`/) {
                let name = String(match.1)
                #expect(skillNames.contains(name), "\(doc) names a skill that doesn't exist: \(name)")
                sources.append("plugins/ui-test-agent/skills/\(name)/SKILL.md")
            }
            if paragraph.contains("README.md") {
                sources.append("README.md")
            }
            #expect(!sources.isEmpty, "\(doc) names no skill or README section")
            let known = try sources.reduce(into: Set<String>()) { $0.formUnion(headings(in: try text($1))) }
            for match in paragraph.matches(of: /"([^"]+)"/) {
                let title = String(match.1)
                #expect(known.contains(title), "\(doc) names a section \"\(title)\" that none of its sources has")
            }
        }
    }

    @Test("Nothing in the plugin names one of this repo's docs files, since the plugin is installed without them")
    func pluginDoesntNameDocs() throws {
        let docs = try docsFiles()
        let plugin = Self.root.appending(path: "plugins/ui-test-agent").standardizedFileURL
        let pluginPath = plugin.path(percentEncoded: false)
        let walker = try #require(FileManager.default.enumerator(at: plugin, includingPropertiesForKeys: nil))
        for case let file as URL in walker where file.pathExtension == "md" {
            let body = try String(contentsOf: file, encoding: .utf8)
            let path = file.standardizedFileURL.path(percentEncoded: false)
            let name = String(path.dropFirst(pluginPath.count).drop { $0 == "/" })
            for doc in docs {
                #expect(!body.contains(doc), "\(name) names \(doc)")
            }
        }
    }

    /// Text with every run of spaces and line breaks made one space, so a match can span a wrapped line.
    private func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" }).joined(separator: " ")
    }

    @Test("AGENTS.md, the README and every skill name the same amoo minimum, and no other amoo commit")
    func amooMinimumAgrees() throws {
        let agents = try oneLine(text("AGENTS.md"))
        let minimum = /need amoo `([0-9a-f]{7,})` or later \(a build of amoo's `main` reports `0\.6\.0\+(\d+)`/
        let match = try #require(agents.firstMatch(of: minimum))
        let commit = String(match.1)
        let build = String(match.2)
        let readme = try oneLine(text("README.md"))
        #expect(readme.contains("amoo `\(commit)` or later"), "README.md names another amoo minimum")
        let writing = try oneLine(text("plugins/ui-test-agent/skills/writing-ui-tests/SKILL.md"))
        #expect(
            writing.contains("need amoo `\(commit)` or later"), "writing-ui-tests' intro names another amoo minimum")
        #expect(writing.contains("with `<n>` \(build) or more"), "writing-ui-tests' intro names another build")
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.skills.path(percentEncoded: false))
        for name in names where !name.hasPrefix(".") {
            let skill = try text("plugins/ui-test-agent/skills/\(name)/SKILL.md")
            let compatibility = skill.split(separator: "\n").first { $0.hasPrefix("compatibility:") }
            #expect(
                compatibility?.contains("amoo at commit \(commit) or later") == true,
                "\(name)'s compatibility line names another amoo minimum")
        }
        let plugin = Self.root.appending(path: "plugins/ui-test-agent")
        let walker = try #require(FileManager.default.enumerator(at: plugin, includingPropertiesForKeys: nil))
        for case let file as URL in walker where file.pathExtension == "md" {
            let body = try oneLine(String(contentsOf: file, encoding: .utf8))
            for named in body.matches(of: /amoo `([0-9a-f]{7,})`/) where String(named.1) != commit {
                Issue.record("\(file.lastPathComponent) names amoo `\(named.1)`; the plugin names only the minimum")
            }
        }
    }

    @Test("Every repo path that AGENTS.md and docs/ write in backticks exists")
    func backtickedPathsExist() throws {
        let placeholders: Set<Character> = ["<", ">", "*", "{", "}", "…"]
        for file in try ["AGENTS.md"] + docsFiles() {
            for match in try text(file).matches(of: /`([^`\s]+)`/) {
                let token = String(match.1)
                guard Self.repoPathPrefixes.contains(where: { token.hasPrefix($0) }),
                    !token.contains(where: { placeholders.contains($0) })
                else { continue }
                #expect(exists(Self.root.appending(path: token)), "\(file) names \(token), which doesn't exist")
            }
        }
    }

    @Test("The release workflow pins every action by commit, and shares CI's checkout and validator pins")
    func releasePins() throws {
        let release = try text(".github/workflows/release.yml")
        let ci = try text(".github/workflows/ci.yml")
        let actions = release.matches(of: /uses: (\S+)/).map { String($0.1) }
        #expect(actions.count == 3)
        for action in actions {
            #expect(action.wholeMatch(of: /[\w.\/-]+@[0-9a-f]{40}/) != nil, "\(action) isn't pinned by commit")
        }
        let validators = release.matches(of: /@anthropic-ai\/claude-code@[0-9.]+|[\w.\/-]+-requirements\.txt/)
            .map { String($0.0) }
        #expect(validators.count == 2)
        for pin in actions.filter({ $0.hasPrefix("actions/checkout@") }) + validators {
            #expect(ci.contains(pin), "release.yml pins \(pin), which ci.yml doesn't")
        }
    }
}
