package dev.dirijor.android.text

enum class Style { Bold, Italic, Code, Strike, Link }
data class Span(val from: Int, val to: Int, val style: Style, val url: String = "")
data class Rich(val text: String, val spans: List<Span> = emptyList())

sealed interface Block {
    data class Heading(val level: Int, val body: Rich) : Block
    data class Paragraph(val body: Rich) : Block
    data class Item(val marker: String, val depth: Int, val body: Rich) : Block
    data class Quote(val body: Rich) : Block
    data class Code(val language: String, val source: String) : Block
    data class Table(val rows: List<List<Rich>>) : Block
    data object Rule : Block
}

/**
 * A reply cut into blocks. Half-written Markdown is normal (a reply streams
 * in), so nothing here can fail: an open fence runs to the end and anything
 * unrecognised is a paragraph.
 */
object Markdown {
    fun parse(text: String): List<Block> {
        val out = ArrayList<Block>()
        val paragraph = ArrayList<String>()
        var item: Triple<String, Int, StringBuilder>? = null
        val quote = ArrayList<String>()

        fun flush() {
            if (paragraph.isNotEmpty()) { out += Block.Paragraph(inline(paragraph.joinToString("\n"))); paragraph.clear() }
            item?.let { (marker, depth, body) -> out += Block.Item(marker, depth, inline(body.toString())) }
            item = null
            if (quote.isNotEmpty()) { out += Block.Quote(inline(quote.joinToString("\n"))); quote.clear() }
        }

        val lines = text.lines()
        var i = 0
        while (i < lines.size) {
            val line = lines[i]
            val t = line.trim()
            val fence = fence(t)
            when {
                fence != null -> {
                    flush()
                    val indent = line.length - line.trimStart().length
                    val code = ArrayList<String>()
                    i++
                    while (i < lines.size && !closes(lines[i].trim(), fence)) {
                        val l = lines[i]
                        code += l.drop(minOf(indent, l.length - l.trimStart().length))
                        i++
                    }
                    out += Block.Code(t.drop(fence.length).trim().substringBefore(' '), code.joinToString("\n"))
                }
                t.isEmpty() -> flush()
                heading(t) > 0 -> { flush(); val n = heading(t); out += Block.Heading(n, inline(t.drop(n).trim().trimEnd('#').trim())) }
                t.length >= 3 && t[0] in "-*_" && t.all { it == t[0] } -> { flush(); out += Block.Rule }
                t[0] == '>' -> { if (quote.isEmpty()) flush(); quote += t.drop(1).trim() }
                t[0] == '|' && i + 1 < lines.size && tableRule(lines[i + 1].trim()) -> {
                    flush()
                    val rows = arrayListOf(cells(t))
                    i += 2
                    while (i < lines.size && lines[i].trim().startsWith("|")) { rows += cells(lines[i].trim()); i++ }
                    i--
                    val width = rows[0].size
                    out += Block.Table(rows.map { r -> List(width) { r.getOrNull(it) ?: Rich("") } })
                }
                marker(line) != null -> { flush(); item = marker(line) }
                item != null -> item!!.third.append(' ').append(t)
                quote.isNotEmpty() -> quote += t
                else -> paragraph += t
            }
            i++
        }
        flush()
        return out
    }

    private fun fence(t: String): String? {
        val c = t.firstOrNull() ?: return null
        if (c != '`' && c != '~') return null
        val run = t.takeWhile { it == c }
        return run.takeIf { it.length >= 3 && !(c == '`' && '`' in t.drop(run.length)) }
    }

    private fun closes(t: String, fence: String) = t.length >= fence.length && t.all { it == fence[0] }

    private fun heading(t: String): Int {
        val n = t.takeWhile { it == '#' }.length
        return if (n in 1..6 && t.getOrNull(n) == ' ') n else 0
    }

    private fun marker(line: String): Triple<String, Int, StringBuilder>? {
        val indent = line.takeWhile { it == ' ' || it == '\t' }.sumOf { (if (it == '\t') 4 else 1).toInt() }
        val t = line.trim()
        if (t.length > 1 && t[0] in "-*+" && t[1] == ' ') {
            val rest = t.drop(2).trim()
            val (mark, body) = when {
                rest.startsWith("[ ] ") -> "☐" to rest.drop(4)
                rest.startsWith("[x] ", ignoreCase = true) -> "☑" to rest.drop(4)
                else -> "•" to rest
            }
            return Triple(mark, indent / 2, StringBuilder(body))
        }
        val digits = t.takeWhile { it in '0'..'9' }
        val rest = t.drop(digits.length)
        if (digits.length !in 1..3 || !(rest.startsWith(". ") || rest.startsWith(") "))) return null
        return Triple("$digits.", indent / 3, StringBuilder(rest.drop(2).trim()))
    }

    private fun tableRule(t: String) = t.startsWith("|") && '-' in t && t.all { it in "|-: " }

    private fun cells(t: String): List<Rich> {
        val out = ArrayList<Rich>()
        val cell = StringBuilder()
        val body = t.removePrefix("|").let { if (it.endsWith("|") && !it.endsWith("\\|")) it.dropLast(1) else it }
        var i = 0
        while (i < body.length) {
            if (body[i] == '\\' && body.getOrNull(i + 1) == '|') { cell.append('|'); i += 2; continue }
            if (body[i] == '|') { out += inline(cell.toString().trim()); cell.setLength(0) } else cell.append(body[i])
            i++
        }
        return out + inline(cell.toString().trim())
    }

    fun inline(s: String): Rich {
        val text = StringBuilder()
        val spans = ArrayList<Span>()
        scan(s, text, spans)
        return Rich(text.toString(), spans)
    }

    private fun scan(s: String, out: StringBuilder, spans: MutableList<Span>) {
        var i = 0
        fun wrap(mark: String, style: Style): Boolean {
            if (!s.startsWith(mark, i)) return false
            val from = i + mark.length
            if (from >= s.length || s[from].isWhitespace()) return false
            // snake_case is a name, not emphasis.
            if (mark[0] == '_' && i > 0 && s[i - 1].isLetterOrDigit()) return false
            var end = s.indexOf(mark, from + 1)
            while (end > 0) {
                val after = s.getOrNull(end + mark.length)
                val open = s[end - 1].isWhitespace() || (mark.length == 1 && after == mark[0]) || (mark[0] == '_' && after?.isLetterOrDigit() == true)
                if (!open) break
                end = s.indexOf(mark, end + (if (mark.length == 1 && after == mark[0]) 2 else 1))
            }
            if (end < 0) return false
            // "**b *i***": the last two close the bold.
            if (mark.length == 2) while (s.getOrNull(end + 2) == mark[0]) end++
            val at = out.length
            scan(s.substring(from, end), out, spans)
            spans += Span(at, out.length, style)
            i = end + mark.length
            return true
        }
        while (i < s.length) {
            val c = s[i]
            when {
                c == '\\' && i + 1 < s.length && s[i + 1] in "\\`*_{}[]()#+-.!|~<>" -> { out.append(s[i + 1]); i += 2 }
                c == '`' -> {
                    val run = s.drop(i).takeWhile { it == '`' }
                    val end = s.indexOf(run, i + run.length)
                    if (end < 0) { out.append(run); i += run.length } else {
                        val code = s.substring(i + run.length, end).let { if (it.length > 2 && it.startsWith(" ") && it.endsWith(" ")) it.trim() else it }
                        spans += Span(out.length, out.length + code.length, Style.Code)
                        out.append(code)
                        i = end + run.length
                    }
                }
                c == '*' && (wrap("**", Style.Bold) || wrap("*", Style.Italic)) -> {}
                c == '_' && (wrap("__", Style.Bold) || wrap("_", Style.Italic)) -> {}
                c == '~' && wrap("~~", Style.Strike) -> {}
                c == '[' || (c == '!' && s.getOrNull(i + 1) == '[') -> {
                    val open = if (c == '!') i + 1 else i
                    val mid = s.indexOf("](", open)
                    val end = if (mid > 0) s.indexOf(')', mid) else -1
                    if (end < 0 || '[' in s.substring(open + 1, mid)) { out.append(c); i++ } else {
                        val at = out.length
                        scan(s.substring(open + 1, mid), out, spans)
                        val url = s.substring(mid + 2, end).substringBefore(" \"").trim()
                        if (web(url)) spans += Span(at, out.length, Style.Link, url)
                        i = end + 1
                    }
                }
                c == 'h' && (i == 0 || !s[i - 1].isLetterOrDigit()) && web(s.substring(i, minOf(s.length, i + 8))) -> {
                    val url = s.drop(i).takeWhile { !it.isWhitespace() && it !in "<>\"`" }.trimEnd('.', ',', ':', ';', '!', '?', '*', '_')
                        .let { if (it.endsWith(")") && '(' !in it) it.dropLast(1) else it }
                    spans += Span(out.length, out.length + url.length, Style.Link, url)
                    out.append(url)
                    i += url.length
                }
                else -> { out.append(c); i++ }
            }
        }
    }

    private fun web(url: String) = url.startsWith("http://") || url.startsWith("https://")
}
