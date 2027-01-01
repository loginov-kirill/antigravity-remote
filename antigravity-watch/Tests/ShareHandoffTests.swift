import Foundation

/// A picture that goes from the share sheet to the app (`Shared/Logic/ShareHandoff.swift`).
enum ShareHandoffTests {
    static func run() {
        TestRunner.group("From the share sheet to the app")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var markup = ShotMarkup(imageSize: CGSize(width: 1320, height: 2868))
        TestRunner.check("a new picture is untouched", markup.isUntouched)
        markup.add([CGPoint(x: 10, y: 20), CGPoint(x: 30, y: 40)])
        TestRunner.check("a line changes it", !markup.isUntouched)

        let sent = ShareHandoff(
            createdAt: now,
            picture: Data(repeating: 7, count: 300_000),
            markup: markup,
            note: "fix this",
            destination: .init(projectId: "p1", projectName: "storefront")
        )
        let package = sent.encoded ?? Data()
        TestRunner.equal("picture, lines, words and project arrive", ShareHandoff.decode(package), sent)
        TestRunner.check("the picture stays as bytes", package.count < 310_000)
        TestRunner.check("broken data opens nothing", ShareHandoff.decode(Data("x".utf8)) == nil)
        TestRunner.check("fresh after a minute", sent.isFresh(now: now.addingTimeInterval(60)))
        TestRunner.check("forgotten after ten", !sent.isFresh(now: now.addingTimeInterval(600)))

        if let target = sent.destination {
            TestRunner.equal("a project means a new chat", QuickDestination(target).title, "New chat in storefront")
        }

        TestRunner.equal("no lines, no extra text", ShareMessage.text("look", hasRedInk: false), "look")
        TestRunner.equal("lines alone explain themselves", ShareMessage.text("", hasRedInk: true), ShareMessage.redInk)
        TestRunner.equal("words come first", ShareMessage.text("look", hasRedInk: true), "look\n\n\(ShareMessage.redInk)")
    }
}
