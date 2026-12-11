package dev.dirijor.android.model

data class Node(val session: Session, val depth: Int)
data class Folder(val project: Project, val nodes: List<Node>, val loudest: Attention)
data class SidebarTree(val pinned: List<Node>, val folders: List<Folder>, val settled: List<Session>)

/** The list as the Mac's sidebar draws it. Pure, so it can be tested. */
object Sidebar {
    fun build(list: SessionList): SidebarTree {
        val shown = list.sessions.filter { !(it.kind == "shell" && it.parent.isNotEmpty()) }
        val (settled, open) = shown.partition { it.settled }
        val ids = open.mapTo(HashSet()) { it.id }
        val children = open.filter { it.parent in ids && it.parent != it.id && !it.pinned }.groupBy { it.parent }
        val nested = children.values.flatten().mapTo(HashSet()) { it.id }
        val placed = HashSet<String>()

        fun walk(s: Session, depth: Int, out: MutableList<Node>) {
            if (!placed.add(s.id)) return
            out += Node(s, minOf(depth, 2))
            children[s.id].orEmpty().sortedByDescending { it.updatedAt }.forEach { walk(it, depth + 1, out) }
        }
        fun nodes(of: List<Session>) = buildList { of.sortedByDescending { it.updatedAt }.forEach { walk(it, 0, this) } }

        val pinned = nodes(open.filter { it.pinned })
        val roots = open.filter { it.id !in nested && !it.pinned }.toMutableList()
        // Two sessions that claim each other as parent would otherwise vanish.
        val reachable = HashSet(placed)
        fun mark(id: String) { if (reachable.add(id)) children[id].orEmpty().forEach { mark(it.id) } }
        roots.forEach { mark(it.id) }
        open.filter { it.id !in reachable }.forEach { if (it.id !in reachable) { roots += it; mark(it.id) } }

        val known = list.projects.associateBy { it.id }
        val found = list.projects.map { it.id }.filter { it != "none" } + roots.map { it.projectId } + "none"
        val order = (list.projectOrder + found).distinct()
        val byProject = roots.groupBy { s -> s.projectId.takeIf { it in known } ?: "none" }
        val folders = order.mapNotNull { id ->
            val rows = nodes(byProject[id] ?: return@mapNotNull null)
            if (rows.isEmpty()) return@mapNotNull null
            Folder(known[id] ?: Project("none", "No project", ""), rows, rows.minOf { it.session.attention })
        }
        return SidebarTree(pinned, folders, settled.sortedByDescending { it.archivedAt })
    }

    /** Every word must be in the title, the project or the branch. Settled last. */
    fun search(list: SessionList, query: String): List<Session> {
        val words = query.lowercase().split(' ').filter { it.isNotBlank() }
        val names = list.projects.associate { it.id to it.name }
        return list.sessions
            .filter { !(it.kind == "shell" && it.parent.isNotEmpty()) }
            .filter { s ->
                val hay = "${s.title} ${names[s.projectId].orEmpty()} ${s.branch}".lowercase()
                words.all { it in hay }
            }
            .sortedWith(compareBy<Session> { it.settled }.thenByDescending { it.updatedAt })
            .take(60)
    }
}

fun age(then: Long, now: Long): String {
    val s = maxOf(0, now - then) / 1000
    return when {
        then == 0L -> ""
        s < 60 -> "now"
        s < 3600 -> "${s / 60}m"
        s < 86_400 -> "${s / 3600}h"
        s < 604_800 -> "${s / 86_400}d"
        else -> "${s / 604_800}w"
    }
}

fun duration(seconds: Long): String = when {
    seconds < 60 -> "${seconds}s"
    seconds < 3600 -> "${seconds / 60}m ${seconds % 60}s"
    else -> "${seconds / 3600}h ${seconds % 3600 / 60}m"
}
