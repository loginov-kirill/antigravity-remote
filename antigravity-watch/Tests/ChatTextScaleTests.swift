import CoreGraphics

enum ChatTextScaleTests {
    static func run() {
        TestRunner.group("iPad chat text size")
        TestRunner.equal("a pinch out grows the text", ChatTextScale.percent(ChatTextScale.pinched(from: 1, magnification: 1.2)), 120)
        TestRunner.equal("a pinch starts from the current size", ChatTextScale.percent(ChatTextScale.pinched(from: 1.4, magnification: 0.5)), 80)
        TestRunner.equal("a small tremor changes nothing", ChatTextScale.percent(ChatTextScale.pinched(from: 1, magnification: 1.02)), 100)
        TestRunner.equal("never above the maximum", ChatTextScale.percent(ChatTextScale.pinched(from: 1.6, magnification: 4)), 180)
        TestRunner.equal("never below the minimum", ChatTextScale.percent(ChatTextScale.pinched(from: 1, magnification: 0.1)), 80)
        TestRunner.equal("a broken value falls back to normal", ChatTextScale.percent(ChatTextScale.clamp(.nan)), 100)
    }
}
