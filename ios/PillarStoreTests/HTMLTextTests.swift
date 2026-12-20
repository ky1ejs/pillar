import Testing
@testable import PillarStore

/// HTML turned to text, for the search index and the app's fallback for a mail its web view can't show.
struct HTMLTextTests {
    @Test func htmlDropsScriptsStylesAndCommentsAndKeepsLines() {
        let html = """
            <html><head><title>T</title><style>p { color: red }</style></head>
            <body><!-- hidden --><script>alert(1)</script>
            <h1>Minutes</h1>Line one<br>Line   two<br/>
            <ul><li>Bulbs</li><li>Shed &amp; key</li></ul>
            <p>&lt;tag&gt; &quot;quoted&quot; caf&#xE9;&nbsp;open</p></body></html>
            """
        #expect(HTMLText.plainText(fromHTML: html) == """
            Minutes
            Line one
            Line two

            • Bulbs
            • Shed & key

            <tag> "quoted" café open
            """)
    }

    @Test func unknownEntitiesAndBareAmpersandsStay() {
        #expect(HTMLText.decodeEntities("Fish & chips &bogus; &#;") == "Fish & chips &bogus; &#;")
    }
}
