package dev.dirijor.android

import dev.dirijor.android.model.*
import dev.dirijor.android.net.Backoff
import dev.dirijor.android.net.PairingLink
import dev.dirijor.android.net.ServerEvent
import dev.dirijor.android.net.SseParser
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PairingLinkTest {
    @Test fun readsTheMacsLink() {
        val p = PairingLink.parse(" http://mac.tail1234.ts.net:7380/?token=abc%2Dd \n")!!
        assertEquals("http://mac.tail1234.ts.net:7380", p.base)
        assertEquals("abc-d", p.token)
        assertFalse("the token must not print", "abc" in p.toString())
    }

    @Test fun refusesAnythingElse() {
        for (bad in listOf(
            "", "hello", "https://example.com", "ftp://mac:7380/?token=a", "http://mac:7380/?token=", "http://mac:7380/?token=a&token=b",
            "http://u:p@mac:7380/?token=a", "http://mac:7380/?token=a#b", "http:///?token=a", "http://mac/?token=a%0d%0aX-Evil:1", "WIFI:S:home;P:x;;",
        )) assertNull(bad, PairingLink.parse(bad))
    }
}

class SseTest {
    private fun feed(text: String): List<ServerEvent> = SseParser().let { p -> text.split("\n").mapNotNull(p::line) }

    @Test fun eventsAndHeartbeats() {
        assertEquals(
            listOf(ServerEvent("ready", "{}"), ServerEvent("message", "{\"a\":1}")),
            feed("event: ready\ndata: {}\n\n: ping\n\nevent: message\ndata: {\"a\":1}\n\n"),
        )
    }

    @Test fun joinsDataLinesAndDropsTheUnfinished() {
        assertEquals(listOf(ServerEvent("message", "a\nb")), feed("data: a\ndata:b\n\nevent: cut\ndata: never"))
    }

    @Test fun anEventWithoutDataIsNothing() = assertEquals(emptyList<ServerEvent>(), feed("event: x\n\n"))

    @Test fun backoffDoublesAndStartsOver() {
        val b = Backoff(250, 4_000)
        assertEquals(listOf(250L, 500L, 1_000L, 2_000L, 4_000L, 4_000L), List(6) { b.take() })
        b.reset()
        assertEquals(250L, b.take())
    }
}

class SessionTest {
    @Test fun readsARow() {
        val s = Session.parse(JSONObject("""{"id":"a","title":"Fix it","surface":"chat","kind":{"claudeCode":{}},"status":{"needsInput":{"_0":"permission"}},
            "approval":{"id":"p","title":"Run","detail":"rm -rf build","reason":null,"ruleLabel":""},"approvalCount":2,"model":{"id":"m","label":"Opus"},"updatedAt":1700000000000,"error":null}"""))
        assertEquals("claude-code", s.kind)
        assertEquals(Status.NeedsInput("permission"), s.status)
        assertEquals(Attention.NeedsYou, s.attention)
        assertEquals("rm -rf build", s.approval!!.detail)
        assertEquals("null must not become a word", "", s.approval.reason)
        assertEquals("", s.error)
        assertEquals(1700000000000, s.updatedAt)
    }

    @Test fun survivesWhatItDoesNotKnow() {
        val s = Session.parse(JSONObject("""{"id":"a","kind":{"agent":{"id":"amp"}},"status":{"dreaming":{}},"surface":"hologram","approval":{"id":""},"ask":{"id":"q","questions":[]}}"""))
        assertEquals("amp", s.kind)
        assertEquals(Status.Idle, s.status)
        assertEquals(Surface.Terminal, s.surface)
        assertNull(s.approval)
        assertNull(s.ask)
    }

    @Test fun exitedKeepsItsCode() =
        assertEquals(Status.Exited(3, "exit"), Session.parse(JSONObject("""{"id":"a","status":{"exited":{"_0":{"code":3,"reason":"exit"}}}}""")).status)
}

class ModelListTest {
    @Test fun theDefaultIsAlwaysThere() {
        val m = ModelList.parse(JSONObject("""{"models":[{"id":"acp:opencode","label":"OpenCode","provider":"acp","available":true}],"default":"claude-haiku-4-5"}"""))
        assertEquals(listOf("claude-code" to "claude-code", "acp" to "opencode"), m.models.map { it.kind to it.mark })
    }
}

class TranscriptTest {
    private fun m(id: String, text: String = id, seq: Long = 0, user: Boolean = false) =
        Message.parse(JSONObject(mapOf("id" to id, "text" to text, "seq" to seq, "role" to if (user) "user" else "agent")))

    @Test fun aMessageReplacesItselfInPlace() {
        val t = Transcript(listOf(m("a"), m("b")), seq = 2).put(m("a", "longer", 5)).put(m("c", seq = 6))
        assertEquals(listOf("longer", "b", "c"), t.messages.map { it.text })
        assertEquals(6, t.seq)
    }

    @Test fun olderPagesGoInFrontOnce() {
        val t = Transcript(listOf(m("c"), m("d")), hasMore = true).older(listOf(m("a"), m("b"), m("c")), false)
        assertEquals(listOf("a", "b", "c", "d"), t.messages.map { it.id })
        assertFalse(t.hasMore)
    }

    @Test fun anUnsentMessageEndsWhenTheMacShowsIt() {
        val o = Outgoing("u1", "hi")
        assertFalse(o.arrived(Transcript(listOf(m("x", "hi", user = true)))))
        assertTrue(o.arrived(Transcript(listOf(m("u1", "hi", user = true)))))
        assertTrue(o.copy(accepted = "mac-9").arrived(Transcript(listOf(m("mac-9")))))
        assertTrue("one under way when the app ended tries again", Outgoing.parse(o.toJson()).waiting)
        assertFalse(Outgoing.parse(o.copy(refusal = "No.").toJson()).waiting)
    }
}

class SidebarTest {
    private fun s(id: String, at: Long, project: String = "p", parent: String = "", kind: String = "claude-code", settled: Boolean = false, pinned: Boolean = false) =
        Session.parse(JSONObject(mapOf("id" to id, "title" to id, "updatedAt" to at, "lastSeenAt" to at, "projectID" to project, "parent" to parent, "kind" to kind,
            "settled" to settled, "pinned" to pinned, "surface" to "chat", "archivedAt" to at)))

    private val projects = listOf(Project("p", "Harbor", "/h"), Project("q", "Quay", "/q"), Project("none", "No project", ""))
    private fun tree(vararg all: Session) = Sidebar.build(SessionList(all.toList(), projects, listOf("q", "p")))

    @Test fun foldersInTheMacsOrderNewestFirstWithChildrenUnderTheirParent() {
        val t = tree(s("old", 1), s("new", 5), s("child", 9, parent = "old"), s("quay", 2, "q"), s("loose", 3, "none"))
        assertEquals(listOf("q", "p", "none"), t.folders.map { it.project.id })
        assertEquals(listOf("new" to 0, "old" to 0, "child" to 1), t.folders[1].nodes.map { it.session.id to it.depth })
    }

    @Test fun settledPinnedAndParentedShells() {
        val t = tree(s("a", 1), s("pane", 2, parent = "a", kind = "shell"), s("done", 3, settled = true), s("pin", 4, pinned = true))
        assertEquals(listOf("pin"), t.pinned.map { it.session.id })
        assertEquals(listOf("a"), t.folders.single().nodes.map { it.session.id })
        assertEquals(listOf("done"), t.settled.map { it.id })
    }

    @Test fun nothingIsLostToALoopOrAMissingParent() {
        val t = tree(s("a", 1, parent = "b"), s("b", 2, parent = "a"), s("c", 3, parent = "gone"), s("d", 4, project = "unheard-of"))
        assertEquals(setOf("a", "b", "c", "d"), t.folders.flatMap { f -> f.nodes.map { it.session.id } }.toSet())
    }

    @Test fun searchNeedsEveryWord() {
        val list = SessionList(listOf(s("Fix login", 1), s("Fix tests", 2, "q"), s("Fix old login", 3, settled = true)), projects, emptyList())
        assertEquals(listOf("Fix login", "Fix old login"), Sidebar.search(list, "login fix").map { it.id })
        assertEquals(listOf("Fix tests"), Sidebar.search(list, "quay").map { it.id })
    }
}

class GridTest {
    private val start = """{"cols":4,"rows":2,"seq":1,"historySize":10,"cursor":{"x":1,"y":0,"visible":true},"modes":{"altScreen":false,"mouse":false},
        "palette":{"fg":"#e6e6e6","bg":"#121318","ansi":["#000000","#cd3131"]},"lines":[{"runs":[{"t":"ab","fg":null,"bg":"#ff0000","a":1}]},{"runs":[{"t":"c","fg":1,"bg":196,"a":0}]}]}"""

    @Test fun snapshotThenDiff() {
        val g = Grid.snapshot(JSONObject(start))
        assertEquals(Run("ab", 0, 0xFFFF0000.toInt(), Run.BOLD), g.lines[0][0])
        assertEquals(0xFFCD3131.toInt(), g.lines[1][0].fg)
        assertEquals(0xFFFF0000.toInt(), g.lines[1][0].bg)
        val d = g.apply(JSONObject("""{"seq":2,"lines":{"1":{"runs":[{"t":"new","fg":null,"bg":null,"a":0}]},"9":{"runs":[]}},"historySize":11}"""))
        assertEquals("new", d.lines[1][0].text)
        assertEquals(g.lines[0], d.lines[0])
        assertEquals(11, d.historySize)
        assertEquals(g.cursor, d.cursor)
    }

    @Test fun emptyRowsUnderTheCursorDoNotCount() {
        val g = Grid.snapshot(JSONObject("""{"cols":4,"lines":[{"runs":[{"t":"$ "}]},{"runs":[{"t":"    "}]},{"runs":[{"t":"    "}]}],"cursor":{"x":2,"y":0,"visible":true}}"""))
        assertEquals(1, g.used)
        assertEquals(2, g.copy(cursor = Cursor(0, 1, true)).used)
        assertEquals(3, g.copy(altScreen = true).used)
    }

    @Test fun widths() {
        assertEquals(listOf(1, 2, 0, 2, 1), listOf('a'.code, 0x4E2D, 0x301, 0x1F600, 0x2500).map(::cellWidth))
    }
}

class WordsTest {
    @Test fun ages() = assertEquals(listOf("", "now", "5m", "3h", "2d", "1w"), listOf(0L, 999_990_000, 999_700_000, 989_200_000, 827_200_000, 395_200_000).map { age(it, 1_000_000_000) })
    @Test fun durations() = assertEquals(listOf("9s", "12m 34s", "1h 2m"), listOf(9L, 754, 3_725).map(::duration))
}
