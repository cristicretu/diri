package diri

// Settings › Plugins: the plugins there are, one row each, and a page for each that says what it can
// do. Allowing one happens only on that page, for exactly the files it was made from.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

PLUGIN_SETTINGS_ROWS :: 64

Plugin_Str :: enum {
	Title, Plugin,
	// The list
	Trust_Note, Add, Add_Ph, Add_Btn, Adding, Cancel, Needs_Approval, Review, Open, What_It_Can_Do, Update, Looking, Newest, Remove,
	// The page of one
	Review_Caution, Allow, Ask_Agent, Version, From_Diri, From_Github, From_Folder, It_Can, It_Can_Nothing, It_Can_Skin, Worth_Checking, Changed,
	// Its tab, when it isn't running
	Tab_Missing, Tab_Needs_Review, Tab_Off, Stop_Changed, Stop_Error, Stop_Too_Long, Stop_Crashed, Stop_Refused, Stop_Updated,
	Tab_Open_Settings, Turn_On, Start_Again,
	// Permissions
	Perm_Threads_Read, Perm_Threads_Send, Perm_Events_Read, Perm_Notes_Read, Perm_Schedules_Read, Perm_Nav, Perm_Git_Read, Perm_Git_Write,
	Perm_Fs_Read, Perm_Fs_Folder, Perm_Skills, Perm_Url_Https, Perm_Images_Https, Perm_Url_App, Perm_Exec, Perm_Mcp, Perm_Server_Url, Perm_Server_Run,
	// What the scan found
	Find_Files, Find_No_Code, Find_Skills, Find_Not_Text, Find_Hidden_Text, Find_Builds_Code, Find_Decodes_Text, Find_Hard_To_Read, Find_Links_To, Find_Skill_Commands,
}

@(private = "file")
PLUGIN_STRINGS := [Locale][Plugin_Str]string{
	.EN = {
		.Title               = "Plugins",
		.Plugin              = "Plugin",
		.Trust_Note          = "Make your own plugins from a folder, or add ones from GitHub. Plugins from other people run third-party code — only allow ones you trust.",
		.Add                 = "Add plugin",
		.Add_Ph              = "owner/repo on GitHub, or a folder",
		.Add_Btn             = "Add",
		.Adding              = "Adding…",
		.Cancel              = "Cancel",
		.Needs_Approval      = "Needs your approval",
		.Review              = "Review",
		.Open                = "Open",
		.What_It_Can_Do      = "What it can do",
		.Update              = "Look for an update",
		.Looking             = "Looking for an update…",
		.Newest              = "%s, up to date",
		.Remove              = "Remove",
		.Review_Caution      = "Only allow plugins from people you trust, especially ones that run programs, MCP servers, or agent skills.",
		.Allow               = "Allow",
		.Ask_Agent           = "Ask an agent to check it",
		.Version             = "Version %s",
		.From_Diri           = "Comes with Diri",
		.From_Github         = "From %s",
		.From_Folder         = "Runs from %s, so its code can change without asking you again",
		.It_Can              = "It can",
		.It_Can_Nothing      = "It only draws its own tab and keeps its own data.",
		.It_Can_Skin         = "Styles Diri's appearance with a custom OS skin. No code runs.",
		.Worth_Checking      = "Worth checking",
		.Changed             = "Its files changed since you allowed it.",
		.Tab_Missing         = "%s is no longer installed.",
		.Tab_Needs_Review    = "%s needs your approval before it runs.",
		.Tab_Off             = "%s is turned off.",
		.Stop_Changed        = "%s changed since you allowed it.",
		.Stop_Error          = "%s ran into an error.",
		.Stop_Too_Long       = "%s stopped responding.",
		.Stop_Crashed        = "%s stopped unexpectedly.",
		.Stop_Refused        = "%s didn't start, because this system couldn't close it off from your files.",
		.Stop_Updated        = "Diri was updated. Restart it to use %s.",
		.Tab_Open_Settings   = "Open settings",
		.Turn_On             = "Turn on",
		.Start_Again         = "Start again",
		.Perm_Threads_Read   = "Read your conversations",
		.Perm_Threads_Send   = "Send messages to your agents",
		.Perm_Events_Read    = "Read events from Slack, GitHub and your other sources",
		.Perm_Notes_Read     = "See the names of your notes",
		.Perm_Schedules_Read = "See your scheduled tasks",
		.Perm_Nav            = "Open conversations, notes, files and changes in Diri when you click",
		.Perm_Git_Read       = "Read the project's git history",
		.Perm_Git_Write      = "Commit, switch branches and change files with git",
		.Perm_Fs_Read        = "Read the project's files, except ones that hold keys",
		.Perm_Fs_Folder      = "Read what is in %s",
		.Perm_Skills         = "Give your agents instructions",
		.Perm_Url_Https      = "Open web pages when you click, with anything it has read in the address",
		.Perm_Images_Https   = "Load images from the web",
		.Perm_Url_App        = "Open links in %s when you click",
		.Perm_Exec           = "Run %s on this computer, with everything that can do",
		.Perm_Mcp            = "Use %s through its MCP server, with everything that can do",
		.Perm_Server_Url     = "Give your agents the %s tools from",
		.Perm_Server_Run     = "Give your agents the %s tools, by running",
		.Find_Files          = "%s",
		.Find_No_Code        = "There is nothing in it to run",
		.Find_Skills         = "It has skills, but manifest.json doesn't list the skills permission",
		.Find_Not_Text       = "%s isn't readable text",
		.Find_Hidden_Text    = "%s has invisible characters, which can disguise what code does",
		.Find_Builds_Code    = "%s tries to make code while it runs, which Diri stops",
		.Find_Decodes_Text   = "%s decodes hidden text",
		.Find_Hard_To_Read   = "%s is compressed, so its code is hard to read",
		.Find_Links_To       = "%s mentions",
		.Find_Skill_Commands = "%s has this in its instructions:",
	},
	.ES = {
		.Title               = "Complementos",
		.Plugin              = "Complemento",
		.Trust_Note          = "Crea tus propios complementos desde una carpeta o añade otros de GitHub. Los de otras personas ejecutan código de terceros: permite solo aquellos en los que confíes.",
		.Add                 = "Añadir complemento",
		.Add_Ph              = "propietario/repo de GitHub, o una carpeta",
		.Add_Btn             = "Añadir",
		.Adding              = "Añadiendo…",
		.Cancel              = "Cancelar",
		.Needs_Approval      = "Falta tu aprobación",
		.Review              = "Revisar",
		.Open                = "Abrir",
		.What_It_Can_Do      = "Qué puede hacer",
		.Update              = "Buscar una actualización",
		.Looking             = "Buscando una actualización…",
		.Newest              = "%s, al día",
		.Remove              = "Quitar",
		.Review_Caution      = "Permite solo complementos de personas en las que confíes, en especial los que ejecutan programas, servidores MCP o habilidades de agentes.",
		.Allow               = "Permitir",
		.Ask_Agent           = "Pedir a un agente que lo revise",
		.Version             = "Versión %s",
		.From_Diri           = "Viene con Diri",
		.From_Github         = "De %s",
		.From_Folder         = "Se ejecuta desde %s, así que su código puede cambiar sin volver a preguntarte",
		.It_Can              = "Puede",
		.It_Can_Nothing      = "Solo dibuja su propia pestaña y guarda sus propios datos.",
		.It_Can_Skin         = "Cambia el aspecto de Diri con un tema de sistema. No ejecuta código.",
		.Worth_Checking      = "Conviene mirar",
		.Changed             = "Sus archivos cambiaron desde que lo permitiste.",
		.Tab_Missing         = "%s ya no está instalado.",
		.Tab_Needs_Review    = "%s necesita tu aprobación antes de ejecutarse.",
		.Tab_Off             = "%s está desactivado.",
		.Stop_Changed        = "%s cambió desde que lo permitiste.",
		.Stop_Error          = "%s encontró un error.",
		.Stop_Too_Long       = "%s dejó de responder.",
		.Stop_Crashed        = "%s se detuvo de forma inesperada.",
		.Stop_Refused        = "%s no se inició porque este sistema no pudo aislarlo de tus archivos.",
		.Stop_Updated        = "Diri se actualizó. Reinícialo para usar %s.",
		.Tab_Open_Settings   = "Abrir ajustes",
		.Turn_On             = "Activar",
		.Start_Again         = "Iniciar de nuevo",
		.Perm_Threads_Read   = "Leer tus conversaciones",
		.Perm_Threads_Send   = "Enviar mensajes a tus agentes",
		.Perm_Events_Read    = "Leer eventos de Slack, GitHub y tus otras fuentes",
		.Perm_Notes_Read     = "Ver los nombres de tus notas",
		.Perm_Schedules_Read = "Ver tus tareas programadas",
		.Perm_Nav            = "Abrir conversaciones, notas, archivos y cambios en Diri cuando haces clic",
		.Perm_Git_Read       = "Leer el historial de git del proyecto",
		.Perm_Git_Write      = "Confirmar, cambiar de rama y modificar archivos con git",
		.Perm_Fs_Read        = "Leer los archivos del proyecto, salvo los que guardan claves",
		.Perm_Fs_Folder      = "Leer lo que hay en %s",
		.Perm_Skills         = "Dar instrucciones a tus agentes",
		.Perm_Url_Https      = "Abrir páginas web cuando haces clic, con cualquier cosa que haya leído en la dirección",
		.Perm_Images_Https   = "Cargar imágenes desde la web",
		.Perm_Url_App        = "Abrir enlaces en %s cuando haces clic",
		.Perm_Exec           = "Ejecutar %s en este ordenador, con todo lo que eso permite",
		.Perm_Mcp            = "Usar %s mediante su servidor MCP, con todo lo que eso permite",
		.Perm_Server_Url     = "Dar a tus agentes las herramientas de %s desde",
		.Perm_Server_Run     = "Dar a tus agentes las herramientas de %s, ejecutando",
		.Find_Files          = "%s",
		.Find_No_Code        = "No tiene nada que ejecutar",
		.Find_Skills         = "Tiene habilidades, pero manifest.json no incluye el permiso skills",
		.Find_Not_Text       = "%s no es texto legible",
		.Find_Hidden_Text    = "%s tiene caracteres invisibles, que pueden ocultar lo que hace el código",
		.Find_Builds_Code    = "%s intenta crear código mientras se ejecuta, y Diri lo impide",
		.Find_Decodes_Text   = "%s descodifica texto oculto",
		.Find_Hard_To_Read   = "%s está comprimido y su código es difícil de leer",
		.Find_Links_To       = "%s menciona",
		.Find_Skill_Commands = "%s tiene esto en sus instrucciones:",
	},
	.ZH = {
		.Title               = "插件",
		.Plugin              = "插件",
		.Trust_Note          = "你可以从本地文件夹编写自己的插件，或从 GitHub 添加插件。来自他人的插件会运行第三方代码，请只允许你信任的插件。",
		.Add                 = "添加插件",
		.Add_Ph              = "GitHub 上的 owner/repo，或一个文件夹",
		.Add_Btn             = "添加",
		.Adding              = "正在添加…",
		.Cancel              = "取消",
		.Needs_Approval      = "需要你的批准",
		.Review              = "查看",
		.Open                = "打开",
		.What_It_Can_Do      = "它能做什么",
		.Update              = "检查更新",
		.Looking             = "正在检查更新…",
		.Newest              = "%s，已是最新版本",
		.Remove              = "移除",
		.Review_Caution      = "请只允许来自你信任的作者的插件，尤其是会运行程序、MCP 服务器或智能体技能的插件。",
		.Allow               = "允许",
		.Ask_Agent           = "让智能体检查",
		.Version             = "版本 %s",
		.From_Diri           = "Diri 自带",
		.From_Github         = "来自 %s",
		.From_Folder         = "从 %s 运行，代码改动后不会再次询问你",
		.It_Can              = "它可以",
		.It_Can_Nothing      = "它只绘制自己的标签页，并保存自己的数据。",
		.It_Can_Skin         = "使用自定义系统外观样式美化 Diri，不运行任何代码。",
		.Worth_Checking      = "值得留意",
		.Changed             = "你允许之后，它的文件有改动。",
		.Tab_Missing         = "%s 已不再安装。",
		.Tab_Needs_Review    = "%s 需要你批准后才能运行。",
		.Tab_Off             = "%s 已关闭。",
		.Stop_Changed        = "你允许之后，%s 有改动。",
		.Stop_Error          = "%s 出错了。",
		.Stop_Too_Long       = "%s 停止响应。",
		.Stop_Crashed        = "%s 意外停止。",
		.Stop_Refused        = "%s 没有启动，因为此系统无法将它与你的文件隔离。",
		.Stop_Updated        = "Diri 已更新。重新启动后即可使用 %s。",
		.Tab_Open_Settings   = "打开设置",
		.Turn_On             = "开启",
		.Start_Again         = "重新启动",
		.Perm_Threads_Read   = "读取你的对话",
		.Perm_Threads_Send   = "向你的智能体发送消息",
		.Perm_Events_Read    = "读取来自 Slack、GitHub 和其他来源的事件",
		.Perm_Notes_Read     = "查看你的笔记名称",
		.Perm_Schedules_Read = "查看你的定时任务",
		.Perm_Nav            = "在你点击时打开 Diri 中的对话、笔记、文件和更改",
		.Perm_Git_Read       = "读取项目的 git 历史",
		.Perm_Git_Write      = "用 git 提交、切换分支和更改文件",
		.Perm_Fs_Read        = "读取项目的文件，保存密钥的文件除外",
		.Perm_Fs_Folder      = "读取 %s 中的内容",
		.Perm_Skills         = "给你的智能体提供指令",
		.Perm_Url_Https      = "在你点击时打开网页，网页地址可能带有它读到的任何内容",
		.Perm_Images_Https   = "从网络加载图片",
		.Perm_Url_App        = "在你点击时打开 %s 链接",
		.Perm_Exec           = "在这台电脑上运行 %s，包括它能做的一切",
		.Perm_Mcp            = "通过 MCP 服务器使用 %s，包括它能做的一切",
		.Perm_Server_Url     = "为你的智能体提供 %s 工具，来自",
		.Perm_Server_Run     = "为你的智能体提供 %s 工具，运行",
		.Find_Files          = "%s",
		.Find_No_Code        = "其中没有可运行的内容",
		.Find_Skills         = "它带有技能，但 manifest.json 没有列出 skills 权限",
		.Find_Not_Text       = "%s 不是可读的文本",
		.Find_Hidden_Text    = "%s 含有不可见字符，可能掩盖代码的作用",
		.Find_Builds_Code    = "%s 试图在运行时生成代码，Diri 会阻止",
		.Find_Decodes_Text   = "%s 会解码隐藏的文本",
		.Find_Hard_To_Read   = "%s 经过压缩，代码难以阅读",
		.Find_Links_To       = "%s 提到",
		.Find_Skill_Commands = "%s 的指令中有：",
	},
	.JA = {
		.Title               = "プラグイン",
		.Plugin              = "プラグイン",
		.Trust_Note          = "フォルダから独自のプラグインを作成したり、GitHub から追加したりできます。他の人のプラグインはサードパーティのコードを実行します。信頼できるものだけ許可してください。",
		.Add                 = "プラグインを追加",
		.Add_Ph              = "GitHub の owner/repo、またはフォルダ",
		.Add_Btn             = "追加",
		.Adding              = "追加中…",
		.Cancel              = "キャンセル",
		.Needs_Approval      = "許可が必要です",
		.Review              = "確認",
		.Open                = "開く",
		.What_It_Can_Do      = "できること",
		.Update              = "アップデートを確認",
		.Looking             = "アップデートを確認中…",
		.Newest              = "%s（最新）",
		.Remove              = "削除",
		.Review_Caution      = "信頼できる作者のプラグインだけ許可してください。特にプログラム、MCP サーバー、エージェントスキルを実行するものは注意が必要です。",
		.Allow               = "許可",
		.Ask_Agent           = "エージェントに確認を頼む",
		.Version             = "バージョン %s",
		.From_Diri           = "Diri 標準搭載",
		.From_Github         = "提供元: %s",
		.From_Folder         = "%s から実行されるため、再確認なしでコードが変更される場合があります",
		.It_Can              = "許可される操作",
		.It_Can_Nothing      = "自分のタブを描画し、自身のデータを保存するだけです。",
		.It_Can_Skin         = "カスタム OS スキンで Diri の外観を変更します。コードは実行されません。",
		.Worth_Checking      = "確認をおすすめします",
		.Changed             = "許可した後にファイルが変更されました。",
		.Tab_Missing         = "%s はインストールされていません。",
		.Tab_Needs_Review    = "%s を実行するには許可が必要です。",
		.Tab_Off             = "%s はオフになっています。",
		.Stop_Changed        = "許可した後に %s が変更されました。",
		.Stop_Error          = "%s でエラーが発生しました。",
		.Stop_Too_Long       = "%s の応答がなくなりました。",
		.Stop_Crashed        = "%s が予期せず停止しました。",
		.Stop_Refused        = "このシステムではファイルから隔離できないため、%s は起動しませんでした。",
		.Stop_Updated        = "Diri が更新されました。%s を使うには再起動してください。",
		.Tab_Open_Settings   = "設定を開く",
		.Turn_On             = "オンにする",
		.Start_Again         = "再起動",
		.Perm_Threads_Read   = "会話の内容を読み取る",
		.Perm_Threads_Send   = "エージェントにメッセージを送信する",
		.Perm_Events_Read    = "Slack や GitHub などのソースからイベントを読み取る",
		.Perm_Notes_Read     = "メモのタイトル一覧を見る",
		.Perm_Schedules_Read = "スケジュールされたタスクを見る",
		.Perm_Nav            = "クリック時に Diri 内の会話・メモ・ファイル・変更を開く",
		.Perm_Git_Read       = "プロジェクトの git 履歴を読み取る",
		.Perm_Git_Write      = "git でコミット、ブランチ切り替え、ファイル変更を行う",
		.Perm_Fs_Read        = "鍵を含むファイルを除き、プロジェクトのファイルを読み取る",
		.Perm_Fs_Folder      = "%s 内のファイルを読み取る",
		.Perm_Skills         = "エージェントに指示を追加する",
		.Perm_Url_Https      = "クリック時に Web ページを開く（読み取った内容が URL に含まれる場合があります）",
		.Perm_Images_Https   = "Web から画像を読み込む",
		.Perm_Url_App        = "クリック時に %s でリンクを開く",
		.Perm_Exec           = "このコンピューター上で %s を実行し、そのすべての機能を使う",
		.Perm_Mcp            = "MCP サーバー経由で %s を使い、そのすべての機能を使う",
		.Perm_Server_Url     = "エージェントに %s ツールを提供、提供元:",
		.Perm_Server_Run     = "エージェントに %s ツールを提供、実行:",
		.Find_Files          = "%s",
		.Find_No_Code        = "実行可能なコードが含まれていません",
		.Find_Skills         = "スキルが含まれていますが、manifest.json に skills 権限がありません",
		.Find_Not_Text       = "%s は読み取れるテキストではありません",
		.Find_Hidden_Text    = "%s に不可視文字が含まれており、コードの内容を隠している可能性があります",
		.Find_Builds_Code    = "%s は実行時にコードを生成しようとしますが、Diri がブロックします",
		.Find_Decodes_Text   = "%s は隠されたテキストをデコードします",
		.Find_Hard_To_Read   = "%s は圧縮されており、コードを読みにくくなっています",
		.Find_Links_To       = "%s の参照先:",
		.Find_Skill_Commands = "%s の指示に含まれる内容:",
	},
	.KO = {
		.Title               = "플러그인",
		.Plugin              = "플러그인",
		.Trust_Note          = "폴더에서 직접 플러그인을 만들거나 GitHub에서 추가할 수 있습니다. 다른 사람이 만든 플러그인은 서드파티 코드를 실행하므로 신뢰할 수 있는 것만 허용하세요.",
		.Add                 = "플러그인 추가",
		.Add_Ph              = "GitHub의 owner/repo 또는 폴더",
		.Add_Btn             = "추가",
		.Adding              = "추가 중…",
		.Cancel              = "취소",
		.Needs_Approval      = "승인 필요",
		.Review              = "검토",
		.Open                = "열기",
		.What_It_Can_Do      = "권한 보기",
		.Update              = "업데이트 확인",
		.Looking             = "업데이트 확인 중…",
		.Newest              = "%s, 최신 버전",
		.Remove              = "제거",
		.Review_Caution      = "신뢰할 수 있는 제작자의 플러그인만 허용하세요. 특히 프로그램, MCP 서버, 에이전트 스킬을 실행하는 플러그인은 주의가 필요합니다.",
		.Allow               = "허용",
		.Ask_Agent           = "에이전트에게 검토 요청",
		.Version             = "버전 %s",
		.From_Diri           = "Diri 기본 제공",
		.From_Github         = "출처: %s",
		.From_Folder         = "%s에서 실행되므로 다시 묻지 않고 코드가 바뀔 수 있습니다",
		.It_Can              = "허용되는 작업",
		.It_Can_Nothing      = "자체 탭만 표시하고 자체 데이터만 보관합니다.",
		.It_Can_Skin         = "사용자 지정 OS 스킨으로 Diri의 외관을 변경합니다. 코드는 실행되지 않습니다.",
		.Worth_Checking      = "확인이 필요한 항목",
		.Changed             = "허용한 이후 파일이 변경되었습니다.",
		.Tab_Missing         = "%s 플러그인이 더 이상 설치되어 있지 않습니다.",
		.Tab_Needs_Review    = "%s 플러그인을 실행하려면 먼저 승인해야 합니다.",
		.Tab_Off             = "%s 플러그인이 꺼져 있습니다.",
		.Stop_Changed        = "허용한 이후 %s 파일이 변경되었습니다.",
		.Stop_Error          = "%s 실행 중 오류가 발생했습니다.",
		.Stop_Too_Long       = "%s 응답이 중지되었습니다.",
		.Stop_Crashed        = "%s 실행이 예기치 않게 중지되었습니다.",
		.Stop_Refused        = "이 시스템에서 파일 접근을 격리할 수 없어 %s 실행이 차단되었습니다.",
		.Stop_Updated        = "Diri가 업데이트되었습니다. %s 플러그인을 사용하려면 다시 시작하세요.",
		.Tab_Open_Settings   = "설정 열기",
		.Turn_On             = "켜기",
		.Start_Again         = "다시 시작",
		.Perm_Threads_Read   = "대화 내용 읽기",
		.Perm_Threads_Send   = "에이전트에 메시지 보내기",
		.Perm_Events_Read    = "Slack, GitHub 및 기타 소스의 이벤트 읽기",
		.Perm_Notes_Read     = "메모 이름 보기",
		.Perm_Schedules_Read = "예약 작업 보기",
		.Perm_Nav            = "클릭 시 Diri에서 대화, 메모, 파일, 변경 사항 열기",
		.Perm_Git_Read       = "프로젝트의 git 기록 읽기",
		.Perm_Git_Write      = "git으로 커밋, 브랜치 전환, 파일 변경",
		.Perm_Fs_Read        = "키가 저장된 파일을 제외한 프로젝트 파일 읽기",
		.Perm_Fs_Folder      = "%s 내부 파일 읽기",
		.Perm_Skills         = "에이전트에 지침 제공",
		.Perm_Url_Https      = "클릭 시 웹 페이지 열기 (읽은 내용이 주소에 포함될 수 있음)",
		.Perm_Images_Https   = "웹에서 이미지 불러오기",
		.Perm_Url_App        = "클릭 시 %s에서 링크 열기",
		.Perm_Exec           = "이 컴퓨터에서 %s 실행 및 해당 프로그램의 모든 작업 수행",
		.Perm_Mcp            = "MCP 서버를 통해 %s 사용 및 해당 서버의 모든 작업 수행",
		.Perm_Server_Url     = "에이전트에 %s 도구 제공, 출처:",
		.Perm_Server_Run     = "에이전트에 %s 도구 제공, 실행:",
		.Find_Files          = "%s",
		.Find_No_Code        = "실행할 수 있는 코드가 없습니다",
		.Find_Skills         = "스킬이 포함되어 있지만 manifest.json에 skills 권한이 명시되지 않았습니다",
		.Find_Not_Text       = "%s — 읽을 수 있는 텍스트가 아님",
		.Find_Hidden_Text    = "%s에 보이지 않는 문자가 포함되어 있어 코드 동작을 숨길 수 있습니다",
		.Find_Builds_Code    = "%s에서 실행 중 코드를 생성하려 하며, Diri가 이를 차단합니다",
		.Find_Decodes_Text   = "%s에서 숨겨진 텍스트를 디코딩합니다",
		.Find_Hard_To_Read   = "%s 파일이 압축되어 있어 코드를 읽기 어렵습니다",
		.Find_Links_To       = "%s에서 언급:",
		.Find_Skill_Commands = "%s 지침에 포함된 내용:",
	},
}

pltr :: proc(loc: Locale, id: Plugin_Str) -> string {
	return PLUGIN_STRINGS[loc][id]
}

// With `what` in its place (temp).
plugin_say :: proc(loc: Locale, id: Plugin_Str, what: string) -> string {
	out, _ := strings.replace(pltr(loc, id), "%s", what, 1, context.temp_allocator)
	return out
}

plugin_finding_say :: proc(loc: Locale, f: Plugin_Audit_Finding) -> string {
	id: Plugin_Str
	switch f.kind {
	case .Bad_Files:         return f.detail
	case .No_Code:           id = .Find_No_Code
	case .Skills_Undeclared: id = .Find_Skills
	case .Not_Text:          id = .Find_Not_Text
	case .Hidden_Text:       id = .Find_Hidden_Text
	case .Builds_Code:       id = .Find_Builds_Code
	case .Decodes_Text:      id = .Find_Decodes_Text
	case .Hard_To_Read:      id = .Find_Hard_To_Read
	case .Links_To:          id = .Find_Links_To
	case .Skill_Commands:    id = .Find_Skill_Commands
	}
	s := plugin_say(loc, id, f.file)
	return len(f.detail) > 0 ? fmt.tprintf("%s %s", s, f.detail) : s
}

// ── State ────────────────────────────────────────────────────────────────────

@(private = "file")
Menu_Item :: enum { Open, What_It_Can_Do, Update, Remove }

Plugin_Review :: struct {
	id:       string, // "": the list is shown
	entry:    Plugin_Lock_Entry,
	manifest: Plugin_Manifest,
	audit:    Plugin_Audit_Report,
	digest:   string, // of the files this page is about
	changed:  bool, // since they were allowed
	err:      string,
}

Plugin_Settings_State :: struct {
	entries:   [dynamic]Plugin_Lock_Entry, // what lock.json says
	loaded:    bool,
	drawn:     bool, // in the frame before
	listed:    bool, // in the commands list, in the frame before
	read:      Plugin_Lock_Stamp,
	form_open: bool,
	field:     Text_Field,
	notice:    string,
	about:     string, // the plugin whose row says that an update is looked for, or that there is none
	review:    Plugin_Review,

	mu:       sync.Mutex, // what the adding thread leaves
	adding:   bool,
	added:    bool,
	added_id: string,
	add_err:  string,
	same:     string, // the id of a plugin that had no update

	vp:                                                Rect,
	add_r, field_r, submit_r, cancel_r:                Rect,
	rows:                                              int,
	row_r, switch_r, more_r, review_r:                 [PLUGIN_SETTINGS_ROWS]Rect,
	menu:                                              int, // the row it is of; -1: closed
	menu_r:                                            Rect,
	menu_items:                                        [Menu_Item]Rect,
	allow_r, agent_r:                                  Rect,
}

g_plugin_set := Plugin_Settings_State{menu = -1}

// Reads the list again. Open tabs of plugins that changed start over.
plugin_settings_refresh :: proc() {
	s := &g_plugin_set
	plugins_ensure_builtins()
	old := s.entries
	s.read = plugin_lock_stamp()
	s.entries = plugin_lock_load().entries
	s.loaded = true
	find :: proc(list: []Plugin_Lock_Entry, id: string) -> ^Plugin_Lock_Entry {
		for &e in list do if e.id == id do return &e
		return nil
	}
	restart := make([dynamic]string, context.temp_allocator)
	for inst in g_plugins {
		a, b := find(old[:], inst.id), find(s.entries[:], inst.id)
		same := a != nil && b != nil && a.tree_sha256 == b.tree_sha256 && a.approved == b.approved && a.enabled == b.enabled && slice.equal(a.approved_perms[:], b.approved_perms[:])
		if !same && !slice.contains(restart[:], inst.id) do append(&restart, strings.clone(inst.id, context.temp_allocator))
	}
	for &e in old do plugin_lock_entry_destroy(&e)
	delete(old)
	for id in restart do plugin_page_invalidate(id)
	skin_plugins_sync(force = true)
}

@(private = "file")
notice :: proc(text: string) {
	replace_str(&g_plugin_set.notice, plugin_sentence(text))
}

// "that is not a folder" as the page says it. One that starts with a file's name keeps it.
@(private = "file")
plugin_sentence :: proc(s: string) -> string {
	word, _, _ := strings.partition(s, " ")
	if len(s) == 0 || strings.contains(word, ".") do return s
	dot := strings.has_suffix(s, ".") ? "" : "."
	return strings.concatenate({strings.to_upper(s[:1], context.temp_allocator), s[1:], dot}, context.temp_allocator)
}

// Opens the page, on one plugin when `id` isn't "".
plugin_settings_show :: proc(app: ^App_State, id: string, from: Rect) {
	plugin_settings_refresh()
	settings_open_tab(app, .Plugins, compute_settings_geom(app, app.win_w, app.win_h).dlg_r, from)
	if len(id) > 0 do review_open(app, id)
}

plugin_review_title :: proc() -> string {
	r := &g_plugin_set.review
	return len(r.id) > 0 ? r.manifest.name : ""
}

@(private = "file")
review_close :: proc(app: ^App_State) {
	s := &g_plugin_set
	r := &s.review
	delete(r.id)
	delete(r.digest)
	delete(r.err)
	plugin_lock_entry_destroy(&r.entry)
	plugin_manifest_destroy(&r.manifest)
	plugin_audit_report_destroy(&r.audit)
	r^ = {}
	s.allow_r, s.agent_r = {}, {}
	app.settings_scroll.offset = 0
}

@(private = "file")
review_open :: proc(app: ^App_State, id: string) {
	id := strings.clone(id, context.temp_allocator)
	g_plugin_set.menu = -1
	review_close(app)
	e := plugin_entry(id)
	if e == nil do return
	r := &g_plugin_set.review
	notice("")
	r.id = strings.clone(id)
	r.entry = clone_lock_entry(e)
	files, err := plugin_files_read(e.install_dir)
	ok := false
	if len(err) == 0 do r.manifest, ok, err = plugin_files_manifest(files)
	if !ok {
		r.manifest = {name = strings.clone(e.name)}
		r.err = strings.clone(plugin_sentence(err))
		return
	}
	r.digest = strings.clone(plugin_files_digest(files))
	r.audit = plugin_audit(files, &r.manifest)
	slice.stable_sort_by(r.manifest.perms.raw[:], proc(a, b: string) -> bool {return plugin_perm_risk(a) > plugin_perm_risk(b)})
	if e.source == PLUGIN_FROM_FOLDER {
		for perm in r.manifest.perms.raw do r.changed ||= !slice.contains(e.approved_perms[:], perm)
	} else {
		r.changed = r.digest != e.tree_sha256
	}
}

// ── Adding, on a thread of its own ───────────────────────────────────────────

@(private = "file")
add_start :: proc(spec: string, id := "") {
	s := &g_plugin_set
	if len(strings.trim_space(spec)) == 0 do return
	sync.guard(&s.mu)
	if s.adding do return
	s.adding = true
	notice("")
	replace_str(&s.about, id)
	if thread.create_and_start_with_poly_data2(strings.clone(spec), g_test_data_dir, add_run, self_cleanup = true) == nil do s.adding = false
}

@(private = "file")
add_run :: proc(spec, test_dir: string) {
	g_test_data_dir = test_dir // each thread has its own
	s := &g_plugin_set
	defer delete(spec)
	defer free_all(context.temp_allocator)
	defer diri_os_request_render()
	res := plugin_install(spec)
	defer plugin_install_result_destroy(&res)
	sync.guard(&s.mu)
	s.adding, s.added = false, true
	if !res.ok do replace_str(&s.add_err, res.err)
	else if res.entry.approved do replace_str(&s.same, res.entry.id) // the files that were allowed
	else do replace_str(&s.added_id, res.entry.id)
}

@(private = "file")
add_finish :: proc(app: ^App_State, open_review := true) -> (adding: bool) {
	s := &g_plugin_set
	sync.mutex_lock(&s.mu)
	adding = s.adding
	done := s.added
	s.added = false
	id, err, same := strings.clone(s.added_id, context.temp_allocator), strings.clone(s.add_err, context.temp_allocator), strings.clone(s.same, context.temp_allocator)
	replace_str(&s.added_id, "")
	replace_str(&s.add_err, "")
	replace_str(&s.same, "")
	sync.mutex_unlock(&s.mu)
	if !done do return
	plugin_settings_refresh()
	if !open_review do return
	replace_str(&s.about, same)
	if len(err) > 0 {
		notice(err)
		return
	}
	s.form_open = false
	field_clear(&s.field)
	if len(same) == 0 do review_open(app, id)
	return
}

// ── Drawing ──────────────────────────────────────────────────────────────────

plugin_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	s := &g_plugin_set
	if !s.loaded || !s.drawn do plugin_settings_refresh() // the page was just opened: an agent may have added one
	s.drawn = true
	adding := add_finish(app)
	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	s.vp = vp
	live := is_top && s.menu < 0 && rect_contains(vp, mx, my)
	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)
	px, pw := pane.x + 28, max(260, pane.w - 56)
	y := pane.y + 62 - scroll_shown(sa)
	if len(s.review.id) > 0 do y = review_draw(dl, app, px, y, pw, th, mx, my, live)
	else do y = list_draw(dl, app, px, y, pw, th, mx, my, live, adding)
	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 12 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)
	if s.menu >= 0 do menu_draw(dl, app, pane, th, mx, my, is_top)
	return
}

// Once a frame.
plugin_settings_tick :: proc(app: ^App_State) {
	s := &g_plugin_set
	if app.settings_tab != .Plugins || !behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) {
		adding := add_finish(app, open_review = false)
		if s.drawn && !adding { // it opens as new
			notice("")
			replace_str(&s.about, "")
			s.form_open = false
			field_clear(&s.field)
		}
		if len(s.review.id) > 0 do review_close(app)
		s.drawn, s.menu = false, -1
	}
	if !behavior_is_open(&app.beh, ID_CMD_MENU) do s.listed = false
}

// The commands list shows the plugins. An agent may have added one since the list was read.
plugin_settings_listed :: proc() {
	s := &g_plugin_set
	if s.loaded && (s.listed || plugin_lock_stamp() == s.read) do return
	s.listed = true
	plugin_settings_refresh()
}

@(private = "file")
button :: proc(dl: ^Draw_List, x, y: f32, label: string, variant: Button_Variant, th: ^Theme, mx, my: f32, live: bool) -> Rect {
	r := Rect{x, y, measure_text(label, 13.5, .Regular) + 32, 30}
	draw_ff_button(dl, r, label, variant, th, .Compact, live && rect_contains(r, mx, my), false, false)
	return r
}

@(private = "file")
list_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y0, pw: f32, th: ^Theme, mx, my: f32, live, adding: bool) -> f32 {
	s := &g_plugin_set
	loc := app.locale
	y := y0
	y += draw_text_wrapped(dl, pltr(loc, .Trust_Note), px, y, pw, 12.5, 18, th.text_muted) + 12
	s.add_r, s.field_r, s.submit_r, s.cancel_r = {}, {}, {}, {}
	if !s.form_open {
		s.add_r = button(dl, px, y, pltr(loc, .Add), .Outline, th, mx, my, live)
	} else {
		add, cancel := pltr(loc, adding ? .Adding : .Add_Btn), pltr(loc, .Cancel)
		aw, cw := measure_text(add, 13.5, .Regular) + 32, measure_text(cancel, 13.5, .Regular) + 32
		s.field_r = {px, y, max(160, pw - aw - cw - 16), 30}
		ime: [4]f32
		draw_ff_text_input(dl, s.field_r, &s.field, pltr(loc, .Add_Ph), true, th, &ime, 9)
		can := !adding && len(strings.trim_space(field_str(&s.field))) > 0
		r := button(dl, s.field_r.x + s.field_r.w + 8, y, add, can ? .Primary : .Outline, th, mx, my, live && can)
		if can do s.submit_r = r
		s.cancel_r = button(dl, r.x + r.w + 8, y, cancel, .Ghost, th, mx, my, live)
	}
	y += 30 + 14
	if len(s.notice) > 0 {
		y += draw_text_wrapped(dl, s.notice, px, y, pw, 12, 18, th.text_secondary) + 8
	}

	ROW_H :: f32(50)
	s.rows = min(len(s.entries), PLUGIN_SETTINGS_ROWS)
	for i in 0 ..< s.rows {
		e := &s.entries[i]
		rr := Rect{px - 12, y, pw + 24, ROW_H} // so what is in it lines up with the rest of the page
		s.row_r[i], s.switch_r[i], s.review_r[i] = rr, {}, {}
		menu_here := s.menu == i
		hov := live && rect_contains(rr, mx, my)
		if hov || menu_here do draw_rect(dl, rr, th.hover_fill, skin_row_radius(th, 10))

		right := rr.x + rr.w - 12
		if e.approved {
			s.switch_r[i] = {right - skin_switch_w(), rr.y + 15, skin_switch_w(), 20}
			draw_settings_switch(dl, s.switch_r[i], e.enabled, live && rect_contains(s.switch_r[i], mx, my), th)
			right -= 34
		} else {
			label := pltr(loc, .Review)
			w := measure_text(label, 13.5, .Regular) + 24
			s.review_r[i] = {right - w, rr.y + 13, w, 24}
			draw_ff_button(dl, s.review_r[i], label, .Outline, th, .Compact, live && rect_contains(s.review_r[i], mx, my), false, false)
			right -= w
		}
		more := Rect{right - 10 - 26, rr.y + 13, 26, 24}
		s.more_r[i] = more
		if hov || menu_here {
			mh := live && rect_contains(more, mx, my)
			if mh || menu_here do draw_rect(dl, more, menu_here ? th.active_fill : th.hover_fill, skin_row_radius(th, 6))
			draw_ui_icon(dl, .Dots_Horizontal, more.x + 13, more.y + 12, 13, mh || menu_here ? th.text : th.text_muted)
			tip_hov(mh, more, tr(loc, .Ev_More), "", 7500 + i)
		}

		draw_ui_icon(dl, e.icon, rr.x + 20, rr.y + 25, 15, e.enabled ? th.text_secondary : th.text_muted)
		tx := rr.x + 40
		tw := more.x - tx - 8
		draw_text_ellipsized(dl, e.name, tx, {tx, rr.y + 7, tw, 20}, tw, 13, th.text)
		under := e.approved ? e.version : pltr(loc, .Needs_Approval)
		if e.source == PLUGIN_FROM_DIRI do under = pltr(loc, .From_Diri)
		if e.id == s.about do under = adding ? pltr(loc, .Looking) : plugin_say(loc, .Newest, e.version)
		draw_text_ellipsized(dl, under, tx, {tx, rr.y + 27, tw, 18}, tw, 12, e.approved ? th.text_muted : th.text_secondary)
		y += ROW_H + 2
	}
	return y
}

@(private = "file")
menu_has :: proc(e: ^Plugin_Lock_Entry, item: Menu_Item) -> bool {
	switch item {
	case .Open:           return e.enabled && e.has_tab
	case .What_It_Can_Do: return true
	case .Update:         return e.source == PLUGIN_FROM_GITHUB
	case .Remove:         return e.source != PLUGIN_FROM_DIRI
	}
	return false
}

@(private = "file")
menu_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	s := &g_plugin_set
	if s.menu >= s.rows {
		s.menu = -1
		return
	}
	e := &s.entries[s.menu]
	LABELS := [Menu_Item]Plugin_Str{.Open = .Open, .What_It_Can_Do = .What_It_Can_Do, .Update = .Update, .Remove = .Remove}
	n, w := 0, f32(150)
	for item in Menu_Item do if menu_has(e, item) {
		n += 1
		w = max(w, measure_text(pltr(app.locale, LABELS[item]), 13, .Regular) + 40)
	}
	h, a := f32(n) * 28 + 12, s.more_r[s.menu]
	y := a.y + a.h + 4
	if y + h > pane.y + pane.h - 8 do y = a.y - h - 4
	s.menu_r = {a.x + a.w - w, y, w, h}
	draw_surface(dl, s.menu_r, 4, 12, th, 2)
	y += 6
	for item in Menu_Item {
		s.menu_items[item] = {}
		if !menu_has(e, item) do continue
		r := Rect{s.menu_r.x + 6, y, w - 12, 28}
		s.menu_items[item] = r
		if is_top && rect_contains(r, mx, my) do draw_rect(dl, r, th.hover_fill, 8)
		draw_text_ellipsized(dl, pltr(app.locale, LABELS[item]), r.x + 10, r, w - 24, 13, item == .Remove ? rgba_hex(0xEF4444) : th.text)
		y += 28
	}
}

@(private = "file")
review_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y0, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	s := &g_plugin_set
	r := &s.review
	loc := app.locale
	y := y0
	s.allow_r, s.agent_r = {}, {}
	para :: proc(dl: ^Draw_List, text: string, x, y, w: f32, col: Color) -> f32 {
		return len(text) > 0 ? y + draw_text_wrapped(dl, text, x, y, w, 13, 20, col) + 2 : y
	}
	if len(r.err) > 0 do return para(dl, r.err, px, y, pw, th.text_secondary)
	y = para(dl, r.manifest.description, px, y, pw, th.text)
	from: string
	switch r.entry.source {
	case PLUGIN_FROM_DIRI: from = pltr(loc, .From_Diri)
	case PLUGIN_FROM_FOLDER: from = plugin_say(loc, .From_Folder, r.entry.source_url)
	case:
		from = plugin_say(loc, .From_Github, strings.trim_suffix(strings.trim_prefix(r.entry.source_url, "https://"), ".git"))
	}
	if r.entry.source != PLUGIN_FROM_DIRI {
		if len(from) > 0 && from[0] >= 'A' && from[0] <= 'Z' {
			from = fmt.tprintf("%s, %s%s", plugin_say(loc, .Version, r.manifest.version), strings.to_lower(from[:1], context.temp_allocator), from[1:])
		} else {
			from = fmt.tprintf("%s, %s", plugin_say(loc, .Version, r.manifest.version), from)
		}
	}
	y = para(dl, from, px, y, pw, th.text_muted)
	if r.entry.approved && r.changed do y = para(dl, pltr(loc, .Changed), px, y + 8, pw, th.text)

	y += 16
	perms := r.manifest.perms.raw[:]
	if len(perms) == 0 {
		y = para(dl, pltr(loc, (r.entry.has_skin && !r.entry.has_tab) ? .It_Can_Skin : .It_Can_Nothing), px, y, pw, th.text)
	} else {
		draw_text_ellipsized(dl, pltr(loc, .It_Can), px, {px, y, pw, 20}, pw, 13, th.text, .Medium)
		y += 26
		for perm in perms do y = line_draw(dl, plugin_perm_say(loc, perm), plugin_perm_risk(perm) >= .High, px, y, pw, th)
	}
	if len(r.audit.findings) > 0 {
		y += 14
		draw_text_ellipsized(dl, pltr(loc, .Worth_Checking), px, {px, y, pw, 20}, pw, 13, th.text, .Medium)
		y += 26
		for f in r.audit.findings do y = line_draw(dl, plugin_finding_say(loc, f), f.risk >= .High, px, y, pw, th)
	}
	if r.entry.source != PLUGIN_FROM_DIRI && (!r.entry.approved || r.changed) && r.audit.level != .Blocked {
		y = para(dl, pltr(loc, .Review_Caution), px, y + 12, pw, th.text_muted)
		y += 8
	} else {
		y += 18
	}
	x := px
	if (!r.entry.approved || r.changed) && r.audit.level != .Blocked {
		s.allow_r = button(dl, x, y, pltr(loc, .Allow), .Primary, th, mx, my, live)
		x += s.allow_r.w + 8
	}
	if r.entry.source != PLUGIN_FROM_DIRI do s.agent_r = button(dl, x, y, pltr(loc, .Ask_Agent), .Outline, th, mx, my, live)
	if len(s.notice) > 0 do y += 40 + draw_text_wrapped(dl, s.notice, px, y + 40, pw, 12, 18, th.text_secondary)
	return y + 34
}

// One thing it can do. What reaches past its own tab has a mark, and comes first.
@(private = "file")
line_draw :: proc(dl: ^Draw_List, text: string, high: bool, px, y, pw: f32, th: ^Theme) -> f32 {
	if high do draw_ui_icon(dl, .Alert_Circle, px + 8, y + 10, 14, th.status_waiting)
	h := draw_text_wrapped(dl, text, px + 24, y, pw - 24, 13, 20, high ? th.text : th.text_secondary)
	return y + h + 6
}

// ── Input ────────────────────────────────────────────────────────────────────

plugin_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	s := &g_plugin_set
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	if len(s.review.id) > 0 && hit(g_set_gen.back_r, x, y) {
		notice("")
		review_close(app)
		return true
	}
	if s.menu >= 0 {
		row := s.menu
		s.menu = -1
		if row >= len(s.entries) do return true
		id := strings.clone(s.entries[row].id, context.temp_allocator)
		for r, item in s.menu_items do if hit(r, x, y) {
			switch item {
			case .Open:           open(app, id)
			case .What_It_Can_Do: review_open(app, id)
			case .Update:         add_start(s.entries[row].spec, id)
			case .Remove:
				plugin_remove(id)
				plugin_settings_refresh()
				plugins_client_changed(app)
			}
		}
		return true
	}
	if !hit(s.vp, x, y) do return false
	if len(s.review.id) > 0 {
		if hit(s.allow_r, x, y) do allow(app)
		else if hit(s.agent_r, x, y) do ask_agent(app)
		else do return false
		return true
	}
	switch {
	case hit(s.add_r, x, y):
		s.form_open = true
		notice("")
		return true
	case hit(s.submit_r, x, y):
		add_start(field_str(&s.field))
		return true
	case hit(s.cancel_r, x, y):
		s.form_open = false
		notice("")
		return true
	case hit(s.field_r, x, y):
		return true
	}
	for i in 0 ..< min(s.rows, len(s.entries)) {
		if !hit(s.row_r[i], x, y) do continue
		e := &s.entries[i]
		id := strings.clone(e.id, context.temp_allocator)
		switch {
		case hit(s.switch_r[i], x, y):
			on := !e.enabled
			done := plugin_set_enabled(id, on)
			plugin_settings_refresh()
			plugins_client_changed(app)
			if on && !done do review_open(app, id) // its files changed: it has to be looked at again
		case hit(s.more_r[i], x, y):
			s.menu = i
		case e.enabled && e.has_tab && !hit(s.review_r[i], x, y):
			open(app, id)
		case:
			review_open(app, id)
		}
		return true
	}
	return false
}

@(private = "file")
open :: proc(app: ^App_State, id: string) {
	behavior_dismiss_top(&app.beh)
	plugin_open_tab(app, id)
}

@(private = "file")
allow :: proc(app: ^App_State) {
	r := &g_plugin_set.review
	id := strings.clone(r.id, context.temp_allocator)
	ok, err := plugin_approve(id, r.digest)
	plugin_settings_refresh()
	if !ok {
		review_open(app, id) // as it is now
		notice(err)
		return
	}
	plugins_client_changed(app)
	notice("")
	review_close(app)
	if e := plugin_entry(id); e != nil && e.has_tab do open(app, id)
}

@(private = "file")
ask_agent :: proc(app: ^App_State) {
	r := &g_plugin_set.review
	prompt := plugin_agent_audit_prompt(&r.entry, &r.manifest)
	behavior_dismiss_top(&app.beh)
	start_new_chat_home(app)
	if app.composer_field.len > 0 do field_append_text(&app.composer_field, "\n\n", true) // a draft stays
	field_append_text(&app.composer_field, prompt, true)
	app.beh.focused_id = ID_COMPOSER_INPUT
}

plugin_settings_escape :: proc(app: ^App_State) -> bool {
	s := &g_plugin_set
	switch {
	case s.menu >= 0:          s.menu = -1
	case len(s.review.id) > 0: review_close(app)
	case s.form_open:          s.form_open = false
	case:                      return false
	}
	return true
}

plugin_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	s := &g_plugin_set
	if !s.form_open || len(s.review.id) > 0 || ev.key == .Escape do return false
	if ev.key == .Enter {
		add_start(field_str(&s.field))
		return true
	}
	if ev.mods & MOD_CMD != 0 {
		#partial switch ev.key {
		case .V:
			field_append_text(&s.field, strings.trim_space(clip_text()))
			return true
		case .C, .X:
			if sel := field_selected_text(&s.field); len(sel) > 0 {
				diri_os_clipboard_set(raw_data(sel), i32(len(sel)))
				if ev.key == .X do field_delete_selection(&s.field)
			}
			return true
		}
	}
	return field_handle_event(&s.field, ev)
}

plugin_settings_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_plugin_set.form_open || len(g_plugin_set.review.id) > 0 do return false
	return field_handle_event(&g_plugin_set.field, ev)
}
