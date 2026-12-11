package dev.dirijor.android.model

import org.json.JSONArray
import org.json.JSONObject

/** One stretch of a terminal line in a single look. Colours are 0xAARRGGBB, or 0 for the default. */
data class Run(val text: String, val fg: Int, val bg: Int, val attrs: Int) {
    companion object { const val BOLD = 1; const val DIM = 2; const val ITALIC = 4; const val UNDERLINE = 8; const val INVERSE = 16; const val STRIKE = 32; const val HIDDEN = 64 }
}
typealias Line = List<Run>

data class Cursor(val x: Int = 0, val y: Int = 0, val visible: Boolean = false)

data class Palette(val fg: Int = 0xFFE6E6E6.toInt(), val bg: Int = 0xFF121318.toInt(), val ansi: List<Int> = emptyList())

data class Grid(
    val cols: Int = 0,
    val lines: List<Line> = emptyList(),
    val cursor: Cursor = Cursor(),
    val historySize: Int = 0,
    val altScreen: Boolean = false,
    val mouse: Boolean = false,
    val palette: Palette = Palette(),
) {
    /** Rows worth showing: empty ones under the cursor would only push the text out of sight. */
    val used: Int get() = if (altScreen) lines.size else
        maxOf(cursor.y, lines.indexOfLast { l -> l.any { it.bg != 0 || it.text.isNotBlank() } }).coerceAtMost(lines.lastIndex) + 1

    fun apply(o: JSONObject): Grid {
        val changed = o.optJSONObject("lines")
        val next = if (changed == null || changed.length() == 0) lines else lines.toMutableList().also { all ->
            for (key in changed.keys()) {
                val row = key.toIntOrNull() ?: continue
                if (row in all.indices) all[row] = line(changed.optJSONObject(key), palette)
            }
        }
        val modes = o.optJSONObject("modes")
        return copy(
            lines = next,
            cursor = o.optJSONObject("cursor")?.let(::cursor) ?: cursor,
            historySize = if (o.has("historySize")) o.int("historySize") else historySize,
            altScreen = modes?.flag("altScreen") ?: altScreen,
            mouse = modes?.let(::mouse) ?: mouse,
        )
    }

    companion object {
        fun snapshot(o: JSONObject): Grid {
            val p = o.optJSONObject("palette")
            val palette = Palette(
                fg = color(p?.opt("fg"), Palette()).takeIf { it != 0 } ?: Palette().fg,
                bg = color(p?.opt("bg"), Palette()).takeIf { it != 0 } ?: Palette().bg,
                ansi = p?.optJSONArray("ansi")?.let { a -> List(a.length()) { color(a.opt(it), Palette()) } }.orEmpty(),
            )
            val modes = o.optJSONObject("modes")
            return Grid(
                cols = o.int("cols"),
                lines = lines(o.optJSONArray("lines"), palette),
                cursor = o.optJSONObject("cursor")?.let(::cursor) ?: Cursor(),
                historySize = o.int("historySize"),
                altScreen = modes?.flag("altScreen") ?: false,
                mouse = modes?.let(::mouse) ?: false,
                palette = palette,
            )
        }

        fun lines(a: JSONArray?, palette: Palette): List<Line> = a.objects().map { line(it, palette) }

        private fun cursor(o: JSONObject) = Cursor(o.int("x"), o.int("y"), o.flag("visible"))
        private fun mouse(o: JSONObject) = o.opt("mouse").let { it == true || (it is Number && it.toInt() != 0) || (it is String && it.isNotEmpty() && it != "none" && it != "off") }

        private fun line(o: JSONObject?, palette: Palette): Line = o?.optJSONArray("runs").objects().map {
            Run(it.str("t"), color(it.opt("fg"), palette), color(it.opt("bg"), palette), it.int("a"))
        }

        private fun color(v: Any?, palette: Palette): Int = when (v) {
            is String -> if (v.length == 7 && v[0] == '#') (v.drop(1).toLongOrNull(16) ?: 0L).toInt() or (0xFF shl 24) else 0
            is Number -> indexed(v.toInt(), palette)
            else -> 0
        }

        private fun shade(x: Int) = if (x == 0) 0 else 55 + x * 40

        private fun indexed(i: Int, palette: Palette): Int {
            fun rgb(r: Int, g: Int, b: Int) = (0xFF shl 24) or (r shl 16) or (g shl 8) or b
            return when (i) {
                in 0..15 -> palette.ansi.getOrElse(i) { 0 }
                in 16..231 -> rgb(shade((i - 16) / 36), shade((i - 16) / 6 % 6), shade((i - 16) % 6))
                in 232..255 -> (8 + (i - 232) * 10).let { rgb(it, it, it) }
                else -> 0
            }
        }
    }
}

/** How many columns a character takes, the way terminals count. */
fun cellWidth(cp: Int): Int = when {
    cp == 0 || cp == 0x200B || cp == 0x200D || cp in 0xFE00..0xFE0F -> 0
    cp < 0x300 -> 1
    Character.getType(cp).let { it == Character.NON_SPACING_MARK.toInt() || it == Character.ENCLOSING_MARK.toInt() } -> 0
    cp in 0x1100..0x115F || cp in 0x2E80..0x303E || cp in 0x3041..0xA4CF || cp in 0xAC00..0xD7A3 || cp in 0xF900..0xFAFF ||
        cp in 0xFE30..0xFE6F || cp in 0xFF00..0xFF60 || cp in 0xFFE0..0xFFE6 || cp in 0x1F300..0x1F64F || cp in 0x1F680..0x1F6FF ||
        cp in 0x1F900..0x1F9FF || cp in 0x20000..0x3FFFD || cp in wide -> 2
    else -> 1
}

private val wide = setOf(0x231A, 0x231B, 0x23E9, 0x23EA, 0x23EB, 0x23EC, 0x23F0, 0x23F3, 0x25FD, 0x25FE, 0x2614, 0x2615, 0x267F, 0x2693, 0x26A1,
    0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A, 0x270B,
    0x2728, 0x274C, 0x274E, 0x2753, 0x2754, 0x2755, 0x2757, 0x2795, 0x2796, 0x2797, 0x27B0, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B55)
