import Foundation

enum WorkflowTitle {
    static func make(repository: String, name: String?) -> String {
        let fallback = "GitHub Actions"
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty,
              parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
              !parts[1].allSatisfy({ $0 == "." }),
              let name, name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil,
              name.rangeOfCharacter(from: .newlines) == nil,
              !name.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || $0.properties.generalCategory == .control
              }) else { return fallback }
        // Check the entire input before clipping. A workflow with no explicit
        // name can be identified by a path, which must stay out of the title.
        let workflow = name.trimmingCharacters(in: .whitespaces)
        guard !workflow.allSatisfy({ $0 == "." }) else { return fallback }

        // Reserve the separator and share the remaining 57 characters.
        // A short workflow leaves more room for a long repository slug.
        let repoLimit = max(28, 57 - workflow.prefix(29).count)
        let slug = parts[1]
        let repo = slug.count <= repoLimit ? String(slug) : String(slug.prefix(repoLimit - 1)) + "…"
        let prefix = repo + " · "
        let title = prefix + workflow
        if title.count <= 60 && title.unicodeScalars.count <= 128 { return title }

        // Leave room for the ellipsis under both the UI and v1 limits.
        var result = prefix
        var remaining = 127 - prefix.unicodeScalars.count
        for character in workflow.prefix(59 - prefix.count) {
            guard character.unicodeScalars.count <= remaining else { break }
            result.append(character)
            remaining -= character.unicodeScalars.count
        }
        return result == prefix ? fallback : result + "…"
    }
}
