package dev.dirijor.android.text

enum class Token { Keyword, String, Number, Comment, Type }
data class Mark(val from: Int, val to: Int, val token: Token)

/** Enough colour to read code by: words, strings, numbers and comments, for any language. */
object Highlight {
    private val words = ("abstract and as async await break case catch class const continue def default defer delete do elif else enum export extends " +
        "false final finally fn for foreach from func function go guard if impl implements import in interface internal is let loop match module mut " +
        "namespace new nil none not null object of open or override package pass private proc protocol protected pub public raise return self static " +
        "struct super suspend switch template this throw throws trait true try type typeof union unless unsafe use using val var virtual void when " +
        "where while with yield").split(' ').toSet()
    private val shell = "case do done echo elif else esac exit export fi for function if in local read return set then while cd sudo".split(' ').toSet()
    private val hashes = setOf("sh", "bash", "zsh", "fish", "shell", "console", "py", "python", "rb", "ruby", "yaml", "yml", "toml", "ini", "dockerfile", "make", "makefile", "r", "perl")
    private val plain = setOf("", "text", "txt", "plain", "diff", "patch", "markdown", "md", "log")

    fun marks(source: String, language: String): List<Mark> {
        val lang = language.lowercase()
        if (lang in plain || source.length > 40_000) return emptyList()
        val isShell = lang in setOf("sh", "bash", "zsh", "fish", "shell", "console")
        val dashes = lang in setOf("sql", "lua", "haskell", "hs")
        val markup = lang in setOf("html", "xml", "svg", "vue")
        val out = ArrayList<Mark>()
        var i = 0
        while (i < source.length) {
            val c = source[i]
            val start = i
            fun lineEnd() = source.indexOf('\n', i).let { if (it < 0) source.length else it }
            when {
                markup && source.startsWith("<!--", i) -> { i = source.indexOf("-->", i).let { if (it < 0) source.length else it + 3 }; out += Mark(start, i, Token.Comment) }
                !isShell && lang !in hashes && !markup && source.startsWith("//", i) -> { i = lineEnd(); out += Mark(start, i, Token.Comment) }
                lang !in hashes && source.startsWith("/*", i) -> { i = source.indexOf("*/", i + 2).let { if (it < 0) source.length else it + 2 }; out += Mark(start, i, Token.Comment) }
                lang in hashes && c == '#' && (i == 0 || source[i - 1].isWhitespace()) -> { i = lineEnd(); out += Mark(start, i, Token.Comment) }
                dashes && source.startsWith("--", i) -> { i = lineEnd(); out += Mark(start, i, Token.Comment) }
                c == '"' || c == '\'' || c == '`' -> {
                    i++
                    while (i < source.length && source[i] != c && (c == '`' || source[i] != '\n')) i += if (source[i] == '\\') 2 else 1
                    i = minOf(i, source.length)
                    if (i < source.length && source[i] == c) { i++; out += Mark(start, i, Token.String) } else if (c == '\'') i = start + 1 else out += Mark(start, i, Token.String)
                }
                c.isDigit() -> { while (i < source.length && (source[i].isLetterOrDigit() || source[i] == '.' || source[i] == '_')) i++; out += Mark(start, i, Token.Number) }
                c.isLetter() || c == '_' || c == '$' || c == '@' -> {
                    i++
                    while (i < source.length && (source[i].isLetterOrDigit() || source[i] == '_' || (isShell && source[i] == '-'))) i++
                    val word = source.substring(start, i)
                    val known = if (isShell) word in shell else if (lang == "sql") word.lowercase() in sql else word in words
                    if (known) out += Mark(start, i, Token.Keyword)
                    else if (!isShell && !markup && word[0].isUpperCase() && word.any { it.isLowerCase() }) out += Mark(start, i, Token.Type)
                }
                else -> i++
            }
        }
        return out
    }

    private val sql = ("select from where insert into values update set delete create table index view drop alter add join left right inner outer on as and or not " +
        "null is in like order by group having limit offset union all distinct primary key references default returning with case when then else end").split(' ').toSet()
}
