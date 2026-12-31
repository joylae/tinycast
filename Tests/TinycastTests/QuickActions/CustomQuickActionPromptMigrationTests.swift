import Foundation
import Testing

@testable import Tinycast

@MainActor
struct CustomQuickActionPromptMigrationTests {
    @Test func mixedFormatsPreservePromptsUntilAnExplicitEdit() throws {
        let scratch = try ScratchDirectory("quick-action-prompt")
        let directory = scratch.url
        let fileURL = directory.appendingPathComponent("quick-actions.json")
        let original = Data(
            """
            [
              {"id":"B54A1400-5907-4569-A61F-D5F8169F60F0","name":"Test",
               "instructions":"test","previewsResult":false,"createdAt":100},
              {"id":"CE15F717-77E1-47EF-98BC-59919FE6E11C","name":"Full prompt",
               "systemPrompt":"Answer in Chinese.","previewsResult":true,"createdAt":200},
              {"id":"11072EB0-A6B5-431E-966F-D453231F9B69","name":"Empty",
               "instructions":"  ","previewsResult":true,"createdAt":300}
            ]
            """.utf8)
        try original.write(to: fileURL)

        let store = CustomQuickActionStore(directory: directory)
        store.load()
        let expected = QuickActionPrompt.boundary + "\n\ntest"
        var action = try #require(store.actions.first)
        #expect(action.instructions == expected)
        #expect(store.actions.count == 2)
        #expect(store.actions.last?.instructions == "Answer in Chinese.")
        #expect(QuickActionPrompt.instructions(for: .custom(action)) == expected)
        #expect(!action.previewsResult)
        #expect(try Data(contentsOf: fileURL) == original)
        store.load()
        #expect(store.actions.first?.instructions == expected)
        action.instructions = "Return a friendly greeting."
        try store.update(action)
        let reopened = CustomQuickActionStore(directory: directory)
        reopened.load()
        #expect(reopened.isAvailable)
        #expect(reopened.actions.count == 2)
        #expect(reopened.actions.first?.instructions == action.instructions)
    }
}
