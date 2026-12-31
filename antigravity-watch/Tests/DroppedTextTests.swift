import Foundation

/// Links and text dragged into a chat (`Shared/Logic/DroppedText.swift`).
enum DroppedTextTests {
    static func run() {
        TestRunner.group("Dropped links and text")
        TestRunner.equal("an empty message", DroppedText.append("https://a.dev", to: ""), "https://a.dev")
        TestRunner.equal("a link after a word", DroppedText.append("https://a.dev", to: "look at"), "look at https://a.dev")
        TestRunner.equal("a space is not doubled", DroppedText.append("https://a.dev", to: "look at "), "look at https://a.dev")
        TestRunner.equal("a paragraph gets its own line", DroppedText.append("one\ntwo", to: "note"), "note\none\ntwo")
        TestRunner.equal("blank edges are dropped", DroppedText.append("\n word \n", to: "a"), "a word")
        TestRunner.equal("blank text changes nothing", DroppedText.append(" \n", to: "a "), "a ")
    }
}
