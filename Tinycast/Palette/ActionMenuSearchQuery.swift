import Foundation

/// A folded menu query reused for every row title in one menu rebuild.
struct ActionMenuSearchQuery {
    private let needle: FuzzyMatch.Query?

    var isEmpty: Bool { needle == nil }

    init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        needle = trimmed.isEmpty ? nil : FuzzyMatch.Query(trimmed)
    }

    func score(_ candidate: String, englishTitle: String? = nil) -> Int? {
        guard let needle else { return 0 }
        var best = FuzzyMatch.score(needle, candidate: candidate)
        func consider(_ alias: String) {
            if let score = FuzzyMatch.score(needle, candidate: alias) {
                best = max(score, best ?? score)
            }
        }
        if let englishTitle, englishTitle != candidate { consider(englishTitle) }
        for alias in Pinyin.aliases(for: candidate) { consider(alias) }
        return best
    }
}
