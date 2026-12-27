package diri

import "core:fmt"

// Settings › Help, the words: what you can do (the row), how (one or two short sentences under
// the picture), and the button that does it. Keys are the commands' own, so a rebinding shows.

// In the order they are shown, a group to a column.
Help_Topic :: enum u8 {
	// Work with agents
	Chat,
	Ask_Another,
	Split_Job,
	Permission,
	Changes,
	Undo,
	// Get around
	Canvas,
	Side_By_Side,
	Ring,
	Terminal,
	Notes,
	Mark_Up,
	// Beyond this window
	Schedule,
	Events,
	Computer,
	Use_Apps,
	Tools,
	Phone,
}

HELP_GROUPS :: 3

help_group :: proc(id: Help_Topic) -> int {
	return int(id) / (len(Help_Topic) / HELP_GROUPS)
}

HELP_GROUP_NAMES := [Locale][HELP_GROUPS]string {
	.EN = {"Work with agents", "Get around", "Beyond this window"},
	.ES = {"Trabaja con agentes", "Muévete por Diri", "Más allá de la ventana"},
	.ZH = {"与智能体协作", "在 Diri 中穿梭", "窗口之外"},
}

// The quiet links under the topics.
Help_Link :: enum u8 {
	Keys,
	Whats_New,
	Guides,
}

HELP_LINKS := [Locale][Help_Link]string {
	.EN = {.Keys = "All keyboard shortcuts", .Whats_New = "What's New", .Guides = "Guides on diri.sh"},
	.ES = {.Keys = "Todos los atajos", .Whats_New = "Novedades", .Guides = "Guías en diri.sh"},
	.ZH = {.Keys = "全部快捷键", .Whats_New = "新功能", .Guides = "diri.sh 上的指南"},
}

// What this system has.
help_topic_here :: proc(id: Help_Topic) -> bool {
	#partial switch id {
	case .Mark_Up:  return HAS_BROWSER
	case .Use_Apps: return HAS_COMPUTER_USE
	case .Phone:    return HAS_PHONE
	}
	return true
}

// The keys at the end of a row, "" when it has none.
help_topic_key :: proc(loc: Locale, id: Help_Topic) -> string {
	#partial switch id {
	case .Chat:         return keys_label(.Session_New)
	case .Ask_Another:  return "@"
	case .Canvas:       return keys_label(.Canvas_Out)
	case .Side_By_Side: return keys_label(.Pane_Split_Right)
	case .Terminal:     return keys_label(.Terminal_New)
	case .Notes:        return keys_label(.Note_New)
	case .Mark_Up:      return keys_label(.Browser_New)
	}
	return ""
}

help_topic_name :: proc(loc: Locale, id: Help_Topic) -> string {
	switch loc {
	case .EN:
		switch id {
		case .Chat:         return "Start a chat"
		case .Ask_Another:  return "Ask another agent"
		case .Split_Job:    return "Split up a big job"
		case .Permission:   return "Say what they may do"
		case .Changes:      return "Check the changes"
		case .Undo:         return "Undo a turn"
		case .Canvas:       return "See every session"
		case .Side_By_Side: return "Put things side by side"
		case .Ring:         return "Open anything fast"
		case .Terminal:     return "Use a terminal"
		case .Notes:        return "Take notes"
		case .Mark_Up:      return "Mark up a web page"
		case .Schedule:     return "Schedule a prompt"
		case .Events:       return "Start from an event"
		case .Computer:     return "Use another computer"
		case .Use_Apps:     return "Let agents use apps"
		case .Tools:        return "Connect your tools"
		case .Phone:        return "Answer from your iPhone"
		}
	case .ES:
		switch id {
		case .Chat:         return "Empieza un chat"
		case .Ask_Another:  return "Pregunta a otro agente"
		case .Split_Job:    return "Reparte un trabajo"
		case .Permission:   return "Decide qué pueden hacer"
		case .Changes:      return "Revisa los cambios"
		case .Undo:         return "Deshaz un turno"
		case .Canvas:       return "Ve todas las sesiones"
		case .Side_By_Side: return "Pon cosas lado a lado"
		case .Ring:         return "Abre algo rápido"
		case .Terminal:     return "Usa una terminal"
		case .Notes:        return "Toma notas"
		case .Mark_Up:      return "Marca una página web"
		case .Schedule:     return "Programa un mensaje"
		case .Events:       return "Empieza con un evento"
		case .Computer:     return "Usa otro ordenador"
		case .Use_Apps:     return "Deja que usen apps"
		case .Tools:        return "Conecta herramientas"
		case .Phone:        return "Responde desde el iPhone"
		}
	case .ZH:
		switch id {
		case .Chat:         return "开始对话"
		case .Ask_Another:  return "问另一个智能体"
		case .Split_Job:    return "拆分大任务"
		case .Permission:   return "决定它们能做什么"
		case .Changes:      return "查看更改"
		case .Undo:         return "撤销一轮"
		case .Canvas:       return "查看全部会话"
		case .Side_By_Side: return "并排摆放"
		case .Ring:         return "快速打开"
		case .Terminal:     return "使用终端"
		case .Notes:        return "记笔记"
		case .Mark_Up:      return "标注网页"
		case .Schedule:     return "定时运行提示词"
		case .Events:       return "由事件启动"
		case .Computer:     return "使用另一台电脑"
		case .Use_Apps:     return "让智能体使用应用"
		case .Tools:        return "连接你的工具"
		case .Phone:        return "用 iPhone 回复"
		}
	}
	return ""
}

// A line to a sentence, two at most.
help_topic_line :: proc(loc: Locale, id: Help_Topic) -> string {
	f :: fmt.tprintf
	ring := keys_label(.Session_New)
	pinch :: ODIN_OS == .Darwin
	switch loc {
	case .EN:
		switch id {
		case .Chat:         return "Choose a project and an agent, then say what you want done.\nNew worktree gives it its own copy to work in."
		case .Ask_Another:  return "Type @ and a name.\nThat agent reads the chat and answers in it."
		case .Split_Job:    return "Ask for several agents.\nEach takes a part, in its own session under yours."
		case .Permission:   return "Claude and Codex ask before risky steps.\nAllow it once, always, or deny it and say why."
		case .Changes:      return "Read every line that changed, and comment on the ones you want done differently."
		case .Undo:         return "Point at a message you sent and choose Revert.\nThe files and the chat go back to before it."
		case .Canvas:       return pinch ? "Pinch with two fingers until every session fits.\nClick one to go in." : "Zoom out until every session fits.\nClick one to go in."
		case .Side_By_Side: return "Keep a chat, a terminal and a note in view together.\nDrag a session in from the sidebar."
		case .Ring:         return len(ring) > 0 ? f("Hold %s, move toward what you want, and let go.", ring) : "Move toward what you want, and click."
		case .Terminal:     return "It opens beside the chat, and the agent can read what's in it."
		case .Notes:        return "Write next to your chats.\nAgents can read a note, add to it and tick things off."
		case .Mark_Up:      return "Open your site, circle what should change, and add the picture to the chat."
		case .Schedule:     return "The agent starts by itself, every weekday at nine or whenever you choose."
		case .Events:       return HAS_SLACK ? "A Slack message, a pull request or a new file can start an agent." : "A pull request, a webhook or a new file can start an agent."
		case .Computer:     return "Sessions on another computer keep going while this one sleeps."
		case .Use_Apps:     return "They click and type in the background.\nYour own pointer stays yours."
		case .Tools:        return "Connect GitHub, Linear or Notion once, and every agent can use it."
		case .Phone:        return "See which session needs you, and reply from wherever you are."
		}
	case .ES:
		switch id {
		case .Chat:         return "Elige un proyecto y un agente, y di qué quieres.\nCon un worktree nuevo trabaja en su propia copia."
		case .Ask_Another:  return "Escribe @ y un nombre.\nEse agente lee el chat y responde en él."
		case .Split_Job:    return "Pide varios agentes.\nCada uno hace una parte, en su propia sesión debajo de la tuya."
		case .Permission:   return "Claude y Codex preguntan antes de algo arriesgado.\nPermítelo una vez, siempre, o recházalo y di por qué."
		case .Changes:      return "Lee cada línea que cambió y comenta las que quieras de otra forma."
		case .Undo:         return "Señala un mensaje tuyo y elige revertir.\nLos archivos y el chat vuelven a como estaban antes."
		case .Canvas:       return pinch ? "Pellizca con dos dedos hasta ver todas las sesiones.\nHaz clic en una para entrar." : "Aleja hasta ver todas las sesiones.\nHaz clic en una para entrar."
		case .Side_By_Side: return "Ten a la vista un chat, una terminal y una nota.\nArrastra una sesión desde la barra lateral."
		case .Ring:         return len(ring) > 0 ? f("Mantén %s, muévete hacia lo que quieras y suelta.", ring) : "Muévete hacia lo que quieras y haz clic."
		case .Terminal:     return "Se abre junto al chat, y el agente puede leer lo que hay en ella."
		case .Notes:        return "Escribe junto a tus chats.\nLos agentes pueden leer la nota, añadir cosas y marcarlas."
		case .Mark_Up:      return "Abre tu sitio, rodea lo que debe cambiar y añade la imagen al chat."
		case .Schedule:     return "El agente empieza solo, cada día laborable a las nueve o cuando elijas."
		case .Events:       return HAS_SLACK ? "Un mensaje de Slack, un pull request o un archivo nuevo pueden iniciar un agente." : "Un pull request, un webhook o un archivo nuevo pueden iniciar un agente."
		case .Computer:     return "Las sesiones en otro ordenador siguen mientras este duerme."
		case .Use_Apps:     return "Hacen clic y escriben en segundo plano.\nTu puntero sigue siendo tuyo."
		case .Tools:        return "Conecta GitHub, Linear o Notion una vez y todos los agentes podrán usarlo."
		case .Phone:        return "Mira qué sesión te necesita y responde desde donde estés."
		}
	case .ZH:
		switch id {
		case .Chat:         return "选择项目和智能体，说出你想做的事。\n新建工作树会给它一份单独的副本。"
		case .Ask_Another:  return "输入 @ 和名字。\n那个智能体会阅读对话并在其中回答。"
		case .Split_Job:    return "让它使用多个智能体。\n每个负责一部分，各有自己的会话，列在你的会话下面。"
		case .Permission:   return "Claude 和 Codex 会在有风险的步骤前询问。\n可以允许一次、始终允许，或拒绝并说明原因。"
		case .Changes:      return "逐行查看改了什么，并在想改的地方留下评论。"
		case .Undo:         return "指向你发送的一条消息并选择还原。\n文件和对话都会回到那之前。"
		case .Canvas:       return pinch ? "双指捏合，直到看到全部会话。\n点击一个即可进入。" : "缩小，直到看到全部会话。\n点击一个即可进入。"
		case .Side_By_Side: return "同时查看对话、终端和笔记。\n从侧边栏拖入会话即可。"
		case .Ring:         return len(ring) > 0 ? f("按住 %s，移向你想要的，然后松开。", ring) : "移向你想要的，然后点击。"
		case .Terminal:     return "它在对话旁打开，智能体能读到其中的内容。"
		case .Notes:        return "在对话旁书写。\n智能体可以阅读、补充并勾选笔记。"
		case .Mark_Up:      return "打开你的网站，圈出要改的地方，把图片加入对话。"
		case .Schedule:     return "智能体会自己开始，每个工作日九点，或任何你选的时间。"
		case .Events:       return HAS_SLACK ? "一条 Slack 消息、一个拉取请求或一个新文件都能启动智能体。" : "一个拉取请求、一个 webhook 或一个新文件都能启动智能体。"
		case .Computer:     return "这台电脑睡眠时，另一台上的会话继续运行。"
		case .Use_Apps:     return "它们在后台点击和输入，你的指针仍归你使用。"
		case .Tools:        return "GitHub、Linear 或 Notion 只需连接一次，所有智能体都能使用。"
		case .Phone:        return "查看哪个会话需要你，在任何地方回复。"
		}
	}
	return ""
}

// The button under the picture. "" where the thing is done on a message of your own.
help_topic_action :: proc(loc: Locale, id: Help_Topic) -> string {
	L :: proc(loc: Locale, en, es, zh: string) -> string {
		switch loc {
		case .EN: return en
		case .ES: return es
		case .ZH: return zh
		}
		return en
	}
	switch id {
	case .Chat:         return L(loc, "New chat", "Nuevo chat", "新对话")
	case .Ask_Another:  return L(loc, "Ask one now", "Preguntar ahora", "现在就问")
	case .Split_Job:    return L(loc, "Start the message", "Empezar el mensaje", "开始写消息")
	case .Permission:   return L(loc, "Change when they ask", "Cambiar cuándo preguntan", "更改询问时机")
	case .Changes:      return L(loc, "Open Changes", "Abrir los cambios", "打开更改")
	case .Undo:         return ""
	case .Canvas:       return L(loc, "Zoom out", "Alejar", "缩小")
	case .Side_By_Side: return L(loc, "Split the window", "Dividir la ventana", "拆分窗口")
	case .Ring:         return L(loc, "Open the ring", "Abrir el anillo", "打开圆环")
	case .Terminal:     return L(loc, "Open a terminal", "Abrir una terminal", "打开终端")
	case .Notes:        return L(loc, "New note", "Nueva nota", "新笔记")
	case .Mark_Up:      return L(loc, "Open the browser", "Abrir el navegador", "打开浏览器")
	case .Schedule:     return L(loc, "Open schedules", "Abrir programados", "打开定时任务")
	case .Events:       return L(loc, "Set up an event", "Configurar un evento", "设置事件")
	case .Computer:     return L(loc, "Add a computer", "Añadir un ordenador", "添加电脑")
	case .Use_Apps:     return L(loc, "Set it up", "Configurarlo", "开始设置")
	case .Tools:        return L(loc, "Connect a tool", "Conectar una", "连接工具")
	case .Phone:        return L(loc, "Connect your iPhone", "Conectar tu iPhone", "连接 iPhone")
	}
	return ""
}
