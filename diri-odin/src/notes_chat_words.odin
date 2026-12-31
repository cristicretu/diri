package diri

Note_Chat_Str :: enum u8 {
	Start,
	Add,
	No_Project,
	Asks,
	Choose,
	Changed,
	Too_Long,
	Bad_Agent,
	Unavailable,
	Unconfirmed,
	Not_Sent,
	Unlink,
	Open,
	Back,
	From,
	Failed,
	Pending,
	Offline,
	Opening,
	Lost,
}

@(rodata)
NOTE_CHAT_STRINGS := [Note_Chat_Str][Locale]string{
	.Start = {.EN = "Ask agent", .ES = "Pedir al agente", .ZH = "交给智能体", .JA = "エージェントに依頼", .KO = "에이전트에게 요청"},
	.Add = {.EN = "Anything to add?", .ES = "¿Algo que añadir?", .ZH = "还有要补充的吗？", .JA = "補足はありますか？", .KO = "덧붙일 말이 있나요?"},
	.No_Project = {.EN = "Add a project to Diri first.", .ES = "Primero añade un proyecto a Diri.", .ZH = "请先在 Diri 中添加项目。", .JA = "先に Diri にプロジェクトを追加してください。", .KO = "먼저 Diri에 프로젝트를 추가하세요."},
	.Asks = {.EN = "asks you", .ES = "te pregunta", .ZH = "向你提问", .JA = "質問があります", .KO = "질문이 있어요"},
	.Choose = {.EN = "Choose a project", .ES = "Elige un proyecto", .ZH = "选择项目", .JA = "プロジェクトを選択", .KO = "프로젝트 선택"},
	.Changed = {.EN = "The note changed or couldn’t be saved. Check it and try again.", .ES = "La nota cambió o no se pudo guardar. Revísala e inténtalo de nuevo.", .ZH = "笔记已更改或无法保存。请核对后重试。", .JA = "ノートが変更されたか、保存できませんでした。確認して再試行してください。", .KO = "노트가 변경되었거나 저장할 수 없습니다. 확인하고 다시 시도하세요."},
	.Too_Long = {.EN = "That is too long to send. Leave some lines out.", .ES = "Es demasiado largo. Quita algunas líneas.", .ZH = "内容过长，请去掉几行。", .JA = "長すぎて送信できません。行を減らしてください。", .KO = "너무 길어 보낼 수 없습니다. 몇 줄을 빼세요."},
	.Bad_Agent = {.EN = "Choose an available agent and model.", .ES = "Elige un agente y modelo disponibles.", .ZH = "请选择可用的智能体和模型。", .JA = "利用可能なエージェントとモデルを選択してください。", .KO = "사용 가능한 에이전트와 모델을 선택하세요."},
	.Unavailable = {.EN = "Chat unavailable. Try again later.", .ES = "Chat no disponible. Inténtalo más tarde.", .ZH = "聊天暂不可用，请稍后重试。", .JA = "後でもう一度お試しください。", .KO = "잠시 후 다시 시도하세요."},
	.Unconfirmed = {.EN = "Delivery unconfirmed. Check chat history before sending again.", .ES = "Envío sin confirmar. Revisa el historial antes de reenviar.", .ZH = "尚未确认送达，再次发送前请核对聊天记录。", .JA = "送信未確認。再送前に履歴を確認してください。", .KO = "전송 미확인. 다시 보내기 전에 기록을 확인하세요."},
	.Not_Sent = {.EN = "Chat couldn’t start. Nothing was sent to the agent.", .ES = "No se inició el chat ni se envió nada al agente.", .ZH = "聊天未启动，没有向智能体发送消息。", .JA = "チャットを開始できず、エージェントに送信されませんでした。", .KO = "채팅을 시작하지 못해 에이전트에게 전송되지 않았습니다."},
	.Unlink = {.EN = "Unlink chat", .ES = "Desvincular", .ZH = "解除关联", .JA = "リンクを解除", .KO = "연결 해제"},
	.From = {.EN = "From", .ES = "De", .ZH = "来自", .JA = "出典", .KO = "출처"},
	.Back = {.EN = "Go to to-do", .ES = "Ir a la tarea", .ZH = "回到待办", .JA = "タスクに移動", .KO = "할 일로 이동"},
	.Open = {.EN = "Open chat", .ES = "Abrir chat", .ZH = "打开聊天", .JA = "チャットを開く", .KO = "채팅 열기"},
	.Failed = {.EN = "Stopped with an error", .ES = "Se detuvo por un error", .ZH = "因错误停止", .JA = "エラーで停止しました", .KO = "오류로 중지됨"},
	.Pending = {.EN = "Starting", .ES = "Iniciando", .ZH = "正在开始", .JA = "開始しています", .KO = "시작하는 중"},
	.Opening = {.EN = "Opening…", .ES = "Abriendo…", .ZH = "正在打开…", .JA = "開いています…", .KO = "여는 중…"},
	.Lost = {.EN = "A to-do lost its chat link. Check chat history.", .ES = "Una tarea perdió su enlace. Revisa el historial.", .ZH = "待办的聊天关联已断开，请查看聊天记录。", .JA = "リンクが解除されました。履歴を確認してください。", .KO = "할 일의 연결이 해제되었습니다. 기록을 확인하세요."},
	.Offline = {.EN = "Offline", .ES = "Sin conexión", .ZH = "离线", .JA = "オフライン", .KO = "오프라인"},
}

note_chat_words :: proc(s: Note_Chat_Str) -> string {
	return NOTE_CHAT_STRINGS[s][g_app.locale]
}
