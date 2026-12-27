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
	.JA = {"エージェントと作業する", "Diri を使いこなす", "このウインドウの外へ"},
	.KO = {"에이전트와 일하기", "Diri 둘러보기", "이 창 너머로"},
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
	.JA = {.Keys = "すべてのショートカット", .Whats_New = "新機能", .Guides = "diri.sh のガイド"},
	.KO = {.Keys = "모든 단축키", .Whats_New = "새로운 기능", .Guides = "diri.sh 가이드"},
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
	case .JA:
		switch id {
		case .Chat:         return "チャットを始める"
		case .Ask_Another:  return "別のエージェントに聞く"
		case .Split_Job:    return "大きな作業を分ける"
		case .Permission:   return "できることを決める"
		case .Changes:      return "変更を確認する"
		case .Undo:         return "ターンを取り消す"
		case .Canvas:       return "全セッションを見る"
		case .Side_By_Side: return "並べて表示する"
		case .Ring:         return "すばやく開く"
		case .Terminal:     return "ターミナルを使う"
		case .Notes:        return "メモを取る"
		case .Mark_Up:      return "Web ページに書き込む"
		case .Schedule:     return "プロンプトを予約する"
		case .Events:       return "イベントから始める"
		case .Computer:     return "別のコンピュータを使う"
		case .Use_Apps:     return "アプリを使わせる"
		case .Tools:        return "ツールをつなぐ"
		case .Phone:        return "iPhone から返信する"
		}
	case .KO:
		switch id {
		case .Chat:         return "채팅 시작하기"
		case .Ask_Another:  return "다른 에이전트에게 묻기"
		case .Split_Job:    return "큰 작업 나누기"
		case .Permission:   return "할 수 있는 일 정하기"
		case .Changes:      return "변경 사항 확인하기"
		case .Undo:         return "턴 되돌리기"
		case .Canvas:       return "모든 세션 보기"
		case .Side_By_Side: return "나란히 놓기"
		case .Ring:         return "빠르게 열기"
		case .Terminal:     return "터미널 사용하기"
		case .Notes:        return "메모하기"
		case .Mark_Up:      return "웹 페이지에 표시하기"
		case .Schedule:     return "프롬프트 예약하기"
		case .Events:       return "이벤트로 시작하기"
		case .Computer:     return "다른 컴퓨터 사용하기"
		case .Use_Apps:     return "앱 사용 허용하기"
		case .Tools:        return "도구 연결하기"
		case .Phone:        return "iPhone에서 답하기"
		}
	}
	return ""
}

// A line to a sentence, two at most. Revert is named as the app names it, in English everywhere (message_actions.odin).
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
		case .Undo:         return "Señala un mensaje tuyo y elige Revert.\nLos archivos y el chat vuelven a como estaban antes."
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
		case .Undo:         return "指向你发送的一条消息并选择 Revert。\n文件和对话都会回到那之前。"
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
	case .JA:
		switch id {
		case .Chat:         return "プロジェクトとエージェントを選び、してほしいことを書きます。\n新規ワークツリーなら専用のコピーで作業します。"
		case .Ask_Another:  return "@ と名前を入力します。\nそのエージェントがチャットを読み、その中で答えます。"
		case .Split_Job:    return "複数のエージェントに頼みます。\nそれぞれが自分のセッションで一部を受け持ちます。"
		case .Permission:   return "Claude と Codex は危険な操作の前に確認します。\n一度だけ、常に許可、または理由を添えて拒否できます。"
		case .Changes:      return "変わった行をすべて読み、直してほしいところにコメントします。"
		case .Undo:         return "送ったメッセージにポインタを合わせ、Revert を選びます。\nファイルとチャットがその前に戻ります。"
		case .Canvas:       return pinch ? "2 本指でピンチすると全セッションが見えます。\nクリックすると中に入ります。" : "縮小すると全セッションが見えます。\nクリックすると中に入ります。"
		case .Side_By_Side: return "チャット、ターミナル、メモを一緒に表示します。\nサイドバーからセッションをドラッグします。"
		case .Ring:         return len(ring) > 0 ? f("%s を長押しし、開きたいものへ動かして離します。", ring) : "開きたいものへ動かしてクリックします。"
		case .Terminal:     return "チャットの横に開き、エージェントも中身を読めます。"
		case .Notes:        return "チャットの横で書けます。\nエージェントもメモを読み、書き足し、チェックを付けられます。"
		case .Mark_Up:      return "サイトを開き、直したいところを囲んで、画像をチャットに追加します。"
		case .Schedule:     return "平日の 9 時でも好きな時間でも、エージェントが自分で始めます。"
		case .Events:       return HAS_SLACK ? "Slack のメッセージ、プルリクエスト、新しいファイルで始められます。" : "プルリクエスト、Webhook、新しいファイルで始められます。"
		case .Computer:     return "このコンピュータのスリープ中も、別のコンピュータのセッションは続きます。"
		case .Use_Apps:     return "バックグラウンドでクリックや入力をします。\nあなたのポインタはそのままです。"
		case .Tools:        return "GitHub、Linear、Notion を一度つなげば、どのエージェントも使えます。"
		case .Phone:        return "どのセッションが待っているかを見て、どこからでも返信できます。"
		}
	case .KO:
		switch id {
		case .Chat:         return "프로젝트와 에이전트를 고르고 원하는 일을 말하세요.\n새 워크트리에서는 별도 사본으로 작업합니다."
		case .Ask_Another:  return "@와 이름을 입력하세요.\n그 에이전트가 채팅을 읽고 그 안에서 답합니다."
		case .Split_Job:    return "여러 에이전트를 요청하세요.\n각자 자기 세션에서 한 부분을 맡습니다."
		case .Permission:   return "Claude와 Codex는 위험한 단계 전에 묻습니다.\n한 번만, 항상 허용하거나 이유를 적어 거부하세요."
		case .Changes:      return "바뀐 줄을 모두 읽고, 고치고 싶은 곳에 댓글을 남기세요."
		case .Undo:         return "보낸 메시지를 가리키고 Revert를 선택하세요.\n파일과 채팅이 그 이전으로 돌아갑니다."
		case .Canvas:       return pinch ? "두 손가락으로 핀치하면 모든 세션이 보입니다.\n클릭하면 들어갑니다." : "축소하면 모든 세션이 보입니다.\n클릭하면 들어갑니다."
		case .Side_By_Side: return "채팅, 터미널, 메모를 함께 보세요.\n사이드바에서 세션을 끌어오면 됩니다."
		case .Ring:         return len(ring) > 0 ? f("%s 길게 누르고, 원하는 쪽으로 움직인 뒤 놓으세요.", ring) : "원하는 쪽으로 움직인 뒤 클릭하세요."
		case .Terminal:     return "채팅 옆에 열리고, 에이전트도 내용을 읽을 수 있습니다."
		case .Notes:        return "채팅 옆에서 쓰세요.\n에이전트도 메모를 읽고, 덧붙이고, 체크할 수 있습니다."
		case .Mark_Up:      return "사이트를 열고 바꿀 곳에 동그라미를 친 뒤, 그림을 채팅에 추가하세요."
		case .Schedule:     return "평일 아홉 시든 원하는 때든 에이전트가 스스로 시작합니다."
		case .Events:       return HAS_SLACK ? "Slack 메시지, 풀 리퀘스트, 새 파일로 에이전트를 시작할 수 있습니다." : "풀 리퀘스트, 웹훅, 새 파일로 에이전트를 시작할 수 있습니다."
		case .Computer:     return "이 컴퓨터가 잠자는 동안에도 다른 컴퓨터의 세션은 계속됩니다."
		case .Use_Apps:     return "백그라운드에서 클릭하고 입력합니다.\n포인터는 그대로 직접 쓰면 됩니다."
		case .Tools:        return "GitHub, Linear, Notion을 한 번만 연결하면 모든 에이전트가 쓸 수 있습니다."
		case .Phone:        return "어떤 세션이 기다리는지 보고, 어디서든 답하세요."
		}
	}
	return ""
}

// The button under the picture. "" where the thing is done on a message of your own.
help_topic_action :: proc(loc: Locale, id: Help_Topic) -> string {
	L :: proc(loc: Locale, en, es, zh, ja, ko: string) -> string {
		switch loc {
		case .EN: return en
		case .ES: return es
		case .ZH: return zh
		case .JA: return ja
		case .KO: return ko
		}
		return en
	}
	switch id {
	case .Chat:         return L(loc, "New chat", "Nuevo chat", "新对话", "新規チャット", "새 채팅")
	case .Ask_Another:  return L(loc, "Ask one now", "Preguntar ahora", "现在就问", "今すぐ聞く", "지금 묻기")
	case .Split_Job:    return L(loc, "Start the message", "Empezar el mensaje", "开始写消息", "メッセージを書く", "메시지 쓰기")
	case .Permission:   return L(loc, "Change when they ask", "Cambiar cuándo preguntan", "更改询问时机", "確認のタイミングを変更", "묻는 시점 바꾸기")
	case .Changes:      return L(loc, "Open Changes", "Abrir los cambios", "打开更改", "変更を開く", "변경 사항 열기")
	case .Undo:         return ""
	case .Canvas:       return L(loc, "Zoom out", "Alejar", "缩小", "縮小する", "축소하기")
	case .Side_By_Side: return L(loc, "Split the window", "Dividir la ventana", "拆分窗口", "ウインドウを分割", "창 나누기")
	case .Ring:         return L(loc, "Open the ring", "Abrir el anillo", "打开圆环", "リングを開く", "링 열기")
	case .Terminal:     return L(loc, "Open a terminal", "Abrir una terminal", "打开终端", "ターミナルを開く", "터미널 열기")
	case .Notes:        return L(loc, "New note", "Nueva nota", "新笔记", "新規メモ", "새 메모")
	case .Mark_Up:      return L(loc, "Open the browser", "Abrir el navegador", "打开浏览器", "ブラウザを開く", "브라우저 열기")
	case .Schedule:     return L(loc, "Open schedules", "Abrir programados", "打开定时任务", "スケジュールを開く", "예약 열기")
	case .Events:       return L(loc, "Set up an event", "Configurar un evento", "设置事件", "イベントを設定", "이벤트 설정")
	case .Computer:     return L(loc, "Add a computer", "Añadir un ordenador", "添加电脑", "コンピュータを追加", "컴퓨터 추가")
	case .Use_Apps:     return L(loc, "Set it up", "Configurarlo", "开始设置", "設定する", "설정하기")
	case .Tools:        return L(loc, "Connect a tool", "Conectar una", "连接工具", "ツールをつなぐ", "도구 연결")
	case .Phone:        return L(loc, "Connect your iPhone", "Conectar tu iPhone", "连接 iPhone", "iPhone をつなぐ", "iPhone 연결")
	}
	return ""
}
