import Foundation

/// Names for files dragged into a chat (`Shared/Logic/DroppedFileName.swift`).
enum DroppedFileNameTests {
    private static func name(_ suggested: String?, _ ext: String) -> String {
        DroppedFileName.make(suggested: suggested, fileExtension: ext, fallback: "drop_1")
    }

    static func run() {
        TestRunner.group("Names of dropped files")
        TestRunner.equal("Files keeps the full name", name("notes.md", "md"), "notes.md")
        TestRunner.equal("Photos offers no extension", name("IMG_0042", "jpg"), "IMG_0042.jpg")
        TestRunner.equal("a converted photo gets the new extension", name("IMG_0042.HEIC", "jpg"), "IMG_0042.jpg")
        TestRunner.equal("jpeg and jpg are the same thing", name("cat.jpeg", "jpg"), "cat.jpeg")
        TestRunner.equal("the case of an extension does not matter", name("SCAN.PDF", "pdf"), "SCAN.PDF")
        TestRunner.equal("a dot inside the name stays", name("Report v1.2", "pdf"), "Report v1.2.pdf")
        TestRunner.equal("no name at all", name(nil, "png"), "drop_1.png")
        TestRunner.equal("a blank name", name("  ", "png"), "drop_1.png")
        TestRunner.equal("a name made of dots", name("..", "png"), "drop_1.png")
        TestRunner.equal("a path cannot leak into the name", name("../../etc/passwd", ""), ".._.._etc_passwd")
        TestRunner.equal("an unknown type keeps the name as is", name("Makefile", ""), "Makefile")
        TestRunner.equal("names outside ASCII stay", name("Отчёт", "pdf"), "Отчёт.pdf")
    }
}
