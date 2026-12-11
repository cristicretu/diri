package dev.dirijor.android

import dev.dirijor.android.text.*
import org.junit.Assert.*
import org.junit.Test

class MarkdownTest {
    private fun styles(r: Rich) = r.spans.map { r.text.substring(it.from, it.to) to it.style }

    @Test fun blocks() {
        val b = Markdown.parse("# Title\n\nOne\ntwo\n\n- a\n  wrapped\n  - b\n1. c\n- [x] d\n\n> q\n> r\n\n---\n```kt\nval x = 1\n```")
        assertEquals(Block.Heading(1, Rich("Title")), b[0])
        assertEquals(Block.Paragraph(Rich("One\ntwo")), b[1])
        assertEquals(listOf(Block.Item("•", 0, Rich("a wrapped")), Block.Item("•", 1, Rich("b")), Block.Item("1.", 0, Rich("c")), Block.Item("☑", 0, Rich("d"))), b.subList(2, 6))
        assertEquals(Block.Quote(Rich("q\nr")), b[6])
        assertEquals(Block.Rule, b[7])
        assertEquals(Block.Code("kt", "val x = 1"), b[8])
    }

    @Test fun halfWrittenIsFine() {
        assertEquals(listOf(Block.Code("", "still going")), Markdown.parse("```\nstill going"))
        assertEquals("a **b", Markdown.inline("a **b").text)
        assertEquals("see [this](http", Markdown.inline("see [this](http").text)
    }

    @Test fun everyPrefixOfAReplyParses() {
        val reply = "# A\n\n**b** `c` [d](https://e.f) ~~g~~ _h_\n\n| a | b |\n|---|---|\n| 1 | \\| |\n\n```swift\nlet a = \"b\"\n```\n- [ ] x\n\\*"
        for (i in 0..reply.length) Markdown.parse(reply.take(i))
        val table = Markdown.parse(reply).filterIsInstance<Block.Table>().single()
        assertEquals(listOf(listOf("a", "b"), listOf("1", "|")), table.rows.map { r -> r.map { it.text } })
    }

    @Test fun inline() {
        assertEquals(listOf("i" to Style.Italic, "b i" to Style.Bold), styles(Markdown.inline("**b *i***")).map { it })
        assertEquals(emptyList<Any>(), styles(Markdown.inline("snake_case_name 2 * 3 * 4")))
        assertEquals(listOf("a*b" to Style.Code), styles(Markdown.inline("`a*b`")))
        val link = Markdown.inline("go https://diri.app/x. now")
        assertEquals("https://diri.app/x", link.spans.single().url)
        assertTrue("only web links open", Markdown.inline("[x](javascript:alert)").spans.isEmpty())
    }
}

class DiffTest {
    @Test fun numbersLinesAndMarksGaps() {
        val d = Diff.parse("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n same\n-- old\n+new\n@@ -10 +10,2 @@ fn\n ctx\n+more\n\\ No newline at end of file\n")
        assertEquals(listOf(LineKind.Same, LineKind.Removed, LineKind.Added, LineKind.Gap, LineKind.Same, LineKind.Added), d.map { it.kind })
        assertEquals(DiffLine(LineKind.Removed, 2, 0, "- old"), d[1])
        assertEquals(11, d.last().new)
    }
    @Test fun nothingInNothingOut() = assertTrue(Diff.parse("").isEmpty())
}

class HighlightTest {
    private fun found(s: String, l: String) = Highlight.marks(s, l).map { s.substring(it.from, it.to) to it.token }

    @Test fun colours() {
        assertEquals(listOf("let" to Token.Keyword, "\"a//b\"" to Token.String, "// c" to Token.Comment), found("let a = \"a//b\" // c", "swift"))
        assertEquals(listOf("# c" to Token.Comment), found("x # c", "py"))
        assertEquals(emptyList<Any>(), found("let a", "text"))
    }
    @Test fun unfinishedCodeIsSafe() { for (s in listOf("\"", "'\\", "/*", "\"a\\")) Highlight.marks(s, "js") }
}
