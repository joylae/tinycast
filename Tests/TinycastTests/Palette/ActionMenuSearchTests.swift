import Foundation
import Testing

@testable import Tinycast

struct ActionMenuSearchTests {
    @Test(arguments: ["fuzhi", "fz", "复制", "  COPY  ", "cpcl"])
    func builtInActionsMatchBothLanguagesAndPinyin(_ input: String) {
        #expect(ActionMenuSearchQuery(input).score("复制到剪贴板", englishTitle: "Copy to Clipboard") != nil)
    }

    @Test func onlyBuiltInTitlesHaveEnglishAliases() throws {
        #expect(ActionMenuSearchQuery("copy").score("复制") == nil)
        #expect(ActionMenuSearchQuery("yinyue").score("播放音乐") != nil)
        let query = ActionMenuSearchQuery("fuzhi")
        let exact = try #require(query.score("复制"))
        let longer = try #require(query.score("复制到剪贴板"))
        #expect(exact > longer)
    }

    @Test func formattedActionTitlesPreserveTheirEnglishArguments() {
        let name = "Notes"
        let paste: LocalizedStringResource = "Paste to \(name)"
        let noun: LocalizedStringResource = "Emoji"
        let pin: LocalizedStringResource = "Pin \(noun)"
        #expect(paste.englishSource() == "Paste to Notes")
        #expect(pin.englishSource() == "Pin Emoji")
        #expect(LocalizedStringResource("apple-shortcuts-section", defaultValue: "Shortcuts").englishSource() == "Shortcuts")
    }

    @Test func aWhitespaceOnlyQueryIsEmptyAndKeepsEveryAction() {
        let query = ActionMenuSearchQuery("  \n")
        #expect(query.isEmpty)
        #expect(query.score("Paste as Plain Text") != nil)
    }

    @Test func aMeaningfulQueryIsNotEmpty() {
        #expect(!ActionMenuSearchQuery("ptxt").isEmpty)
    }

    @Test func aNonContiguousQueryMatchesFuzzily() {
        #expect(ActionMenuSearchQuery("ptxt").score("Paste as Plain Text") != nil)
    }

    @Test func anUnmatchedActionIsRemoved() {
        #expect(ActionMenuSearchQuery("ptxt").score("Copy to Clipboard") == nil)
    }

    /// The strongest result is what drives the menu's highlight.
    @Test func anExactTitleOutscoresALongerOne() throws {
        let query = ActionMenuSearchQuery("paste")
        let exact = try #require(query.score("Paste"))
        let longer = try #require(query.score("Paste as Plain Text"))
        #expect(exact > longer)
    }

    @Test func matchingIgnoresCaseAndDiacritics() {
        #expect(ActionMenuSearchQuery("resume").score("Résumé") != nil)
    }

    @Test func outerWhitespaceDoesNotAffectMatching() {
        #expect(ActionMenuSearchQuery("  paste  ").score("Paste to Finder") != nil)
    }
}
