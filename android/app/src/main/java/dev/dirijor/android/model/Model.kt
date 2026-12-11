package dev.dirijor.android.model

import org.json.JSONArray
import org.json.JSONObject

enum class Surface { Chat, Terminal, Note }

sealed interface Status {
    data object Working : Status
    data object Starting : Status
    data object Idle : Status
    data class NeedsInput(val what: String) : Status
    data class Exited(val code: Int, val reason: String) : Status
}

/** What a session wants from its owner, loudest first. */
enum class Attention { NeedsYou, Failed, Working, Unread, None }

data class Approval(val id: String, val title: String, val detail: String, val reason: String, val ruleLabel: String)
data class AskOption(val label: String, val description: String)
data class AskQuestion(val header: String, val question: String, val multiSelect: Boolean, val options: List<AskOption>)
data class Ask(val id: String, val questions: List<AskQuestion>)
data class NeedsInput(val summary: String, val excerpt: String, val options: List<String>)

data class Session(
    val id: String,
    val title: String,
    val kind: String,
    val surface: Surface,
    val status: Status,
    val projectId: String,
    val cwd: String,
    val parent: String,
    val modelLabel: String,
    val activity: String,
    val turnStartedAt: Long,
    val error: String,
    val branch: String,
    val updatedAt: Long,
    val lastSeenAt: Long,
    val archivedAt: Long,
    val pinned: Boolean,
    val settled: Boolean,
    val approval: Approval?,
    val approvalCount: Int,
    val ask: Ask?,
    val needsInput: NeedsInput?,
) {
    val busy get() = status == Status.Working || status == Status.Starting
    val asking get() = status is Status.NeedsInput || approval != null || ask != null
    val attention: Attention
        get() = when {
            asking -> Attention.NeedsYou
            error.isNotEmpty() -> Attention.Failed
            busy -> Attention.Working
            status is Status.Exited -> Attention.None
            surface == Surface.Chat && lastSeenAt < updatedAt -> Attention.Unread
            else -> Attention.None
        }

    companion object {
        fun parse(o: JSONObject): Session {
            val ask = o.optJSONObject("ask")?.let { a ->
                Ask(a.str("id"), a.optJSONArray("questions").objects().map { q ->
                    AskQuestion(q.str("header"), q.str("question"), q.flag("multiSelect"),
                        q.optJSONArray("options").objects().map { AskOption(it.str("label"), it.str("description")) })
                })
            }?.takeIf { it.id.isNotEmpty() && it.questions.isNotEmpty() }
            return Session(
                id = o.str("id"),
                title = o.str("title"),
                kind = kind(o.opt("kind")),
                surface = when (o.str("surface")) { "chat" -> Surface.Chat; "note" -> Surface.Note; else -> Surface.Terminal },
                status = status(o.optJSONObject("status")),
                projectId = o.str("projectID"),
                cwd = o.str("cwd"),
                parent = o.str("parentID").ifEmpty { o.str("parent") },
                modelLabel = o.optJSONObject("model")?.str("label").orEmpty(),
                activity = o.str("activity"),
                turnStartedAt = o.num("turnStartedAt"),
                error = o.str("error"),
                branch = o.str("gitBranch"),
                updatedAt = o.num("updatedAt"),
                lastSeenAt = o.num("lastSeenAt"),
                archivedAt = o.num("archivedAt"),
                pinned = o.flag("pinned"),
                settled = o.flag("settled"),
                approval = o.optJSONObject("approval")?.takeIf { it.str("id").isNotEmpty() }?.let {
                    Approval(it.str("id"), it.str("title"), it.str("detail"), it.str("reason"), it.str("ruleLabel"))
                },
                approvalCount = o.int("approvalCount"),
                ask = ask,
                needsInput = o.optJSONObject("needsInput")?.let {
                    NeedsInput(it.str("summary"), it.str("promptExcerpt"), it.optJSONArray("options").strings())
                },
            )
        }

        private fun kind(v: Any?): String = when (v) {
            is String -> v
            is JSONObject -> v.optJSONObject("agent")?.str("id") ?: v.keys().asSequence().firstOrNull().orEmpty()
            else -> ""
        }.let { if (it == "claudeCode") "claude-code" else it }

        private fun status(o: JSONObject?): Status {
            val key = o?.keys()?.asSequence()?.firstOrNull() ?: return Status.Idle
            return when (key) {
                "working" -> Status.Working
                "starting" -> Status.Starting
                "needsInput" -> Status.NeedsInput(o.optJSONObject(key)?.str("_0").orEmpty())
                "exited" -> o.optJSONObject(key)?.optJSONObject("_0").let { Status.Exited(it?.int("code") ?: 0, it?.str("reason").orEmpty()) }
                else -> Status.Idle
            }
        }
    }
}

data class Project(val id: String, val name: String, val root: String, val branch: String = "", val lastUsedAt: Long = 0) {
    companion object {
        fun parse(o: JSONObject) = Project(o.str("id"), o.str("name"), o.str("root"), o.str("branch"), o.num("lastUsedAt"))
    }
}

data class SessionList(val sessions: List<Session>, val projects: List<Project>, val projectOrder: List<String>) {
    companion object {
        fun parse(o: JSONObject) = SessionList(
            o.optJSONArray("sessions").objects().map(Session::parse).filter { it.id.isNotEmpty() },
            o.optJSONArray("projects").objects().map(Project::parse),
            o.optJSONObject("sidebar")?.optJSONArray("projectOrder").strings(),
        )
    }
}

data class Step(val label: String, val kind: String, val running: Boolean, val failed: Boolean)
data class Asked(val question: String, val answer: String, val denied: Boolean)

data class Message(
    val id: String,
    val fromUser: Boolean,
    val text: String,
    val steps: List<Step>,
    val asked: List<Asked>,
    val attachments: List<String>,
    val startedAt: Long,
    val workedSeconds: Long,
    val error: String,
    val state: String,
    val seq: Long,
) {
    val streaming get() = state == "streaming"
    val queued get() = state == "queued"

    companion object {
        fun parse(o: JSONObject) = Message(
            id = o.str("id"),
            fromUser = o.str("role") == "user",
            text = o.str("text"),
            steps = o.optJSONArray("steps").objects().map { Step(it.str("label"), it.str("kind"), it.flag("running"), it.flag("failed")) },
            asked = o.optJSONArray("asked").objects().map { Asked(it.str("question"), it.str("answer"), it.flag("denied")) },
            attachments = o.optJSONArray("attachments").objects().map { it.str("name") },
            startedAt = o.num("startedAt"),
            workedSeconds = o.num("workedSeconds"),
            error = o.str("error"),
            state = o.str("state"),
            seq = o.num("seq"),
        )
    }
}

data class AgentModel(val id: String, val label: String, val provider: String, val available: Boolean) {
    val kind get() = when (provider) { "claude" -> "claude-code"; else -> provider }
    /** Whose mark to show: an agent reached through a shared protocol has its own. */
    val mark get() = if (provider == "acp") id.substringAfter(':') else kind
}

data class ModelList(val models: List<AgentModel>, val default: String) {
    companion object {
        fun parse(o: JSONObject): ModelList {
            val default = o.str("default")
            val models = o.optJSONArray("models").objects().map { AgentModel(it.str("id"), it.str("label"), it.str("provider"), it.optBoolean("available", true)) }
            // The Mac can start its default model before it has the maker's list to show.
            val missing = default.isNotEmpty() && models.none { it.id == default }
            return ModelList(if (missing) listOf(AgentModel(default, default, maker(default), true)) + models else models, default)
        }

        private fun maker(id: String) = when {
            id.startsWith("acp:") -> "acp"
            id.startsWith("gpt") || id.startsWith("codex") || id.startsWith("o") -> "codex"
            id.startsWith("gemini") -> "gemini"
            else -> "claude"
        }
    }
}

data class ChangedFile(val path: String, val oldPath: String, val status: String, val added: Int, val removed: Int, val binary: Boolean) {
    companion object {
        fun parseAll(a: JSONArray?) = a.objects().map {
            ChangedFile(it.str("path"), it.str("oldPath"), it.str("status"), it.int("added"), it.int("removed"), it.flag("binary"))
        }
    }
}
