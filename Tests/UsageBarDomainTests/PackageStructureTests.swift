import XCTest

struct PackageDependencyGraph {
    let adjacency: [String: Set<String>]

    static func parse(packageContent: String) -> PackageDependencyGraph {
        var adj: [String: Set<String>] = [:]

        let targetPattern = #"\.(?:executableT|testT|t)arget\s*\(\s*name:\s*"([^"]+)"([\s\S]*?)\n\s*\),?"#
        guard let regex = try? NSRegularExpression(pattern: targetPattern) else {
            return PackageDependencyGraph(adjacency: [:])
        }

        let nsString = packageContent as NSString
        let matches = regex.matches(in: packageContent, range: NSRange(location: 0, length: nsString.length))

        for match in matches {
            let targetName = nsString.substring(with: match.range(at: 1))
            let targetBody = nsString.substring(with: match.range(at: 2))
            var deps: Set<String> = []

            let depPattern = #"dependencies:\s*\[([^\]]*)\]"#
            if let depRegex = try? NSRegularExpression(pattern: depPattern),
               let depMatch = depRegex.firstMatch(in: targetBody, range: NSRange(location: 0, length: (targetBody as NSString).length)) {
                let depsString = (targetBody as NSString).substring(with: depMatch.range(at: 1))
                let itemRegex = try! NSRegularExpression(pattern: #""([^"]+)""#)
                let itemMatches = itemRegex.matches(in: depsString, range: NSRange(location: 0, length: (depsString as NSString).length))
                for itemMatch in itemMatches {
                    deps.insert((depsString as NSString).substring(with: itemMatch.range(at: 1)))
                }
            }

            adj[targetName] = deps
        }

        return PackageDependencyGraph(adjacency: adj)
    }

    func transitiveDependencies(of root: String) -> Set<String> {
        var visited: Set<String> = []
        var queue = Array(adjacency[root] ?? [])

        while !queue.isEmpty {
            let current = queue.removeFirst()
            if visited.insert(current).inserted {
                if let next = adjacency[current] {
                    queue.append(contentsOf: next.subtracting(visited))
                }
            }
        }
        return visited
    }
}

final class PackageStructureTests: XCTestCase {
    private var packageSwiftContent: String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Repository Root
            .appendingPathComponent("Package.swift")
        return try! String(contentsOf: url, encoding: .utf8)
    }

    func testExecutableDoesNotDependOnUsageBarCoreDirectlyOrTransitively() {
        let graph = PackageDependencyGraph.parse(packageContent: packageSwiftContent)
        let direct = graph.adjacency["quota-finch"] ?? []
        let transitive = graph.transitiveDependencies(of: "quota-finch")

        XCTAssertTrue(direct.contains("UsageBarRuntime"), "quota-finch must depend on UsageBarRuntime")
        XCTAssertFalse(direct.contains("UsageBarCore"), "quota-finch must not directly depend on UsageBarCore")
        XCTAssertFalse(transitive.contains("UsageBarCore"), "quota-finch must not transitively depend on UsageBarCore")
    }

    func testNegativeControlTransitiveDependencyGraphCatchesIndirectCoreDependency() {
        let badManifest = """
        // swift-tools-version:5.9
        import PackageDescription
        let package = Package(
            name: "bad-manifest",
            targets: [
                .executableTarget(
                    name: "quota-finch",
                    dependencies: ["LegacyBridge"]
                ),
                .target(
                    name: "LegacyBridge",
                    dependencies: ["UsageBarCore"]
                ),
                .target(name: "UsageBarCore")
            ]
        )
        """
        let graph = PackageDependencyGraph.parse(packageContent: badManifest)
        let direct = graph.adjacency["quota-finch"] ?? []
        let transitive = graph.transitiveDependencies(of: "quota-finch")

        XCTAssertFalse(direct.contains("UsageBarCore"), "Negative control: not directly dependent")
        XCTAssertTrue(transitive.contains("UsageBarCore"), "Transitive graph checker must detect indirect Core dependency")
    }

    func testLayeringInvariants() {
        let graph = PackageDependencyGraph.parse(packageContent: packageSwiftContent)

        // Domain has no dependencies
        let domainDeps = graph.adjacency["UsageBarDomain"] ?? []
        XCTAssertTrue(domainDeps.isEmpty, "UsageBarDomain must have no dependencies")

        // Providers depends only on Domain
        let providerDeps = graph.adjacency["UsageBarProviders"] ?? []
        XCTAssertEqual(providerDeps, ["UsageBarDomain"], "UsageBarProviders must depend only on UsageBarDomain")

        // Runtime depends on Domain and Providers, not Core
        let runtimeDeps = graph.adjacency["UsageBarRuntime"] ?? []
        XCTAssertTrue(runtimeDeps.contains("UsageBarDomain"))
        XCTAssertTrue(runtimeDeps.contains("UsageBarProviders"))
        XCTAssertFalse(runtimeDeps.contains("UsageBarCore"))
    }
}
