import Testing
@testable import ArriveActions

struct WorkflowTitleTests {
    @Test func keepsOnlyTheRepositoryAndWorkflowName() {
        #expect(WorkflowTitle.make(repository: "owner/arrive", name: "  CI  ") == "arrive · CI")
        #expect(WorkflowTitle.make(repository: "team/mac.tools_1", name: "Déployer 🚀") == "mac.tools_1 · Déployer 🚀")
        for repository in ["", "arrive", "/arrive", "owner/", "org/../project", "org/..", "org/ci\n"] {
            #expect(WorkflowTitle.make(repository: repository, name: "CI") == "GitHub Actions")
        }
    }

    @Test func rejectsUnsafeNamesBeforeShortening() {
        let unsafe: [String?] = [
            nil, "", "  ", "...", ".github/workflows/test.yml", #"build\file"#,
            "https://example.invalid", "data:secret", "\tCI", "Build\nCI", "Run\u{0}",
            "CI\u{2028}test", "CI\u{2029}test", "CI\u{202E}abc", "\u{2066}test",
            String(repeating: "a", count: 100) + "/secret"
        ]
        for name in unsafe {
            #expect(WorkflowTitle.make(repository: "org/arrive", name: name) == "GitHub Actions")
        }
    }

    @Test func sharesSpaceBetweenLongLabelsAndPreservesTheExactBoundary() {
        let slug = String(repeating: "r", count: 100)
        let workflow = String(repeating: "w", count: 100)
        let both = WorkflowTitle.make(repository: "org/" + slug, name: workflow)
        #expect(both.count == 60)
        #expect(both.hasPrefix("rr") && both.contains("… · ww") && both.hasSuffix("…"))
        let short = WorkflowTitle.make(repository: "org/" + slug, name: "CI")
        #expect(short.count == 60 && short.hasSuffix("… · CI"))
        let exact = String(repeating: "e", count: 51)
        #expect(WorkflowTitle.make(repository: "org/arrive", name: exact) == "arrive · " + exact)
        #expect(WorkflowTitle.make(repository: "org/arrive", name: exact + "x") == "arrive · " + exact.prefix(50) + "…")
    }

    @Test func preservesWholeGraphemesAndTheWireScalarLimit() {
        let family = "👨‍👩‍👧‍👦"
        let title = WorkflowTitle.make(repository: "org/arrive", name: String(repeating: family, count: 50))
        #expect(title == "arrive · " + String(repeating: family, count: 16) + "…")
        #expect(title.unicodeScalars.count <= 128)
        let oversize = "a" + String(repeating: "\u{0301}", count: 128)
        #expect(WorkflowTitle.make(repository: "org/arrive", name: oversize) == "GitHub Actions")
    }
}
