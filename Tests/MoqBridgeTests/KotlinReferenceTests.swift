import ExtensionKit
import Testing

@Suite("KotlinReference")
struct KotlinReferenceTests {
    @Test("Braces stay only where the next character would continue the Kotlin name", arguments: [
        ("", "$id"), ("/x", "$id/x"), (".x", "$id.x"), ("-x", "$id-x"), (" x", "$id x"), ("{x", "$id{x"),
        ("€", "$id€"), (#"\n"#, #"$id\n"#), (#"\$x"#, #"$id\$x"#),
        ("_x", "${id}_x"), ("x", "${id}x"), ("X", "${id}X"), ("1", "${id}1"),
        ("é", "${id}é"), ("名", "${id}名"), ("٣", "${id}٣"), ("Ⅷ", "${id}Ⅷ"),
    ])
    func braces(following: String, expected: String) {
        #expect(KotlinReference.joining(["", following], with: "id") == expected)
    }

    @Test("The text around a read is never rewritten", arguments: [
        ([], ""), (["a"], "a"), (["", "", ""], "$id$id"), (["a", "b", "/c"], "a${id}b$id/c"),
        ([#"\\"#, ""], #"\\$id"#), ([#"\${id}/"#, "/"], #"\${id}/$id/"#), ([#"\$"#, "x"], #"\$${id}x"#),
    ])
    func surroundingText(parts: [String], expected: String) {
        #expect(KotlinReference.joining(parts, with: "id") == expected)
    }
}
