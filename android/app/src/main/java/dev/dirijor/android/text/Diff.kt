package dev.dirijor.android.text

enum class LineKind { Same, Added, Removed, Gap }
data class DiffLine(val kind: LineKind, val old: Int, val new: Int, val text: String)

object Diff {
    private val hunk = Regex("""^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@""")

    fun parse(patch: String): List<DiffLine> {
        val out = ArrayList<DiffLine>()
        var old = 0
        var new = 0
        // Counted down, so a removed line reading "-- x" is never taken for a header.
        var oldLeft = 0
        var newLeft = 0
        for (line in patch.removeSuffix("\n").split('\n')) {
            if (oldLeft <= 0 && newLeft <= 0) {
                val m = hunk.find(line) ?: continue
                old = m.groupValues[1].toInt()
                new = m.groupValues[3].toInt()
                oldLeft = m.groupValues[2].toIntOrNull() ?: 1
                newLeft = m.groupValues[4].toIntOrNull() ?: 1
                if (out.isNotEmpty() || minOf(old, new) > 1) out += DiffLine(LineKind.Gap, 0, 0, "")
                continue
            }
            val text = line.drop(1).removeSuffix("\r")
            when (line.firstOrNull()) {
                '+' -> { out += DiffLine(LineKind.Added, 0, new++, text); newLeft-- }
                '-' -> { out += DiffLine(LineKind.Removed, old++, 0, text); oldLeft-- }
                '\\' -> {}
                else -> { out += DiffLine(LineKind.Same, old++, new++, text); oldLeft--; newLeft-- }
            }
        }
        return out
    }
}
