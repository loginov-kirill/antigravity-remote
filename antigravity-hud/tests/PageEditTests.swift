import Foundation

/// The live page editor for Safari on the iPad (`src/PageEditCore.swift`).
enum PageEditTests {
    static func run() {
        TestRunner.group("Live page edits")

        let prompt = PageEditCore.prompt(from: [
            "request": " make [1] bigger ",
            "url": "https://example.com/pricing",
            "marks": [["n": 1, "selector": "#cta"]],
            "secret": "stays out"
        ]) ?? ""
        TestRunner.check("the request comes first", prompt.hasPrefix("Request:\nmake [1] bigger\n"))
        TestRunner.check("marks reach the model", prompt.contains("\"selector\":\"#cta\""))
        TestRunner.check("unknown fields do not", !prompt.contains("stays out"))
        TestRunner.check("an empty request is refused", PageEditCore.prompt(from: ["request": "  "]) == nil)

        let answer = """
        ```json
        {"reply": "Bigger now", "css": "#cta { font-size: 20px !important; }", "texts": [{"selector": "#cta", "text": "Start"}, {"text": "no selector"}], "needsCode": false}
        ```
        """
        let parsed = PageEditCore.result(fromAnswer: answer)
        TestRunner.equal("a fenced answer is read", parsed?.reply, "Bigger now")
        TestRunner.equal("a text without a selector is dropped", parsed?.texts, [.init(selector: "#cta", text: "Start")])
        TestRunner.check("prose is not an edit", PageEditCore.result(fromAnswer: "I made it bigger") == nil)
        TestRunner.check("an empty object is not an edit", PageEditCore.result(fromAnswer: "{}") == nil)

        func cli(_ frame: [String: Any], asList: Bool = false) -> Data {
            let root: Any = asList ? [["type": "system"], frame] : frame
            return (try? JSONSerialization.data(withJSONObject: root)) ?? Data()
        }
        let good: [String: Any] = ["type": "result", "is_error": false, "result": answer]
        TestRunner.equal("CLI output as one object", PageEditCore.result(fromCLIOutput: cli(good))?.reply, "Bigger now")
        TestRunner.equal("CLI output as a list", PageEditCore.result(fromCLIOutput: cli(good, asList: true))?.reply, "Bigger now")
        TestRunner.check("a CLI error is not an edit",
                         PageEditCore.result(fromCLIOutput: cli(["type": "result", "is_error": true, "result": answer])) == nil)

        let marks = PageEditCore.markSelectors(from: ["marks": [["n": 1, "selector": "#cta"], ["n": 12, "selector": "main > p"], ["n": "x"]]])
        let short = PageEditCore.result(
            fromAnswer: #"{"reply": "ok", "css": "@1, @12 > b { margin: 0 } @media print { @1 { top: 0 } }", "texts": [{"selector": "@12", "text": "a@1.example"}]}"#,
            marks: marks
        )
        TestRunner.equal("mark numbers become selectors", short?.css,
                         "#cta, main > p > b { margin: 0 } @media print { #cta { top: 0 } }")
        TestRunner.equal("in texts only the selector is a mark", short?.texts, [.init(selector: "main > p", text: "a@1.example")])

        TestRunner.equal("imports are dropped", PageEditCore.safeCSS("@import 'https://x.example/a.css'; a { color: red }"), "a { color: red }")
        TestRunner.equal("network images are dropped, the rest stays",
                         PageEditCore.safeCSS("a { color: red; background: url(https://x.example/p?q=1); margin: 0 }"),
                         "a { color: red;  margin: 0 }")
        TestRunner.equal("gradients stay", PageEditCore.safeCSS("a { background: linear-gradient(red, blue) }"), "a { background: linear-gradient(red, blue) }")
    }
}
