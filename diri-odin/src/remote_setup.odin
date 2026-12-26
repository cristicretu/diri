package diri

// Settings › Hosts › ⋯ › Set up…: one host's way from "can't reach" to "wakes when I press Wake".
// The first list is what Diri sees for itself, from the state of the link and ssh's own words: one
// step is open at a time, the first that isn't done. The last list is what only someone at the
// computer can check. Between them, how the host is woken (remote_wake.odin).
//
// A Windows PC gets more: one line to run there before it answers, its host key to trust, and its wake
// settings to put right from here (remote_win_setup.odin). Without a host the page is only that line.
//
// Find looks the network address up: a connected host is asked which adapter it is on; another one
// is in this computer's neighbour table when both are on the same network. Nothing found is logged.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

Remote_Setup_Str :: enum u8 {
	Menu,
	Title,          // %s = host
	Connect,
	Again,
	Answers,
	Answers_How,
	Trusted,
	Trusted_How,
	Key,
	Key_How,
	Ready,
	Agents,
	Installing,     // %s = an agent
	Install_Failed, // %s: %s = why
	Wake,
	Wake_Missed,
	Missed_Home,    // no home address is set
	Missed_Away,    // %d = port
	Mac,
	Mac_Find,
	Mac_Finding,
	Mac_None,
	Mac_Bad,
	Addr,
	Addr_Bad,
	Port,
	Save,
	By_Hand,
	Bios,
	Bios_How,
	Adapter,
	Adapter_How,
	Fast,
	Fast_How,
	Sleep,
	Sleep_How,
	Router,
	Router_How,     // %d = port
	Test,
	Test_How,
	Copy,
	// a Windows PC (remote_win_setup.odin)
	New,
	New_Title,
	Line_How,
	Line_Does,
	Line_Server,
	Line_Firewall,
	Line_Key,
	Line_Says,
	No_Key,
	Make_Key,
	Key_Failed,
	Trust_How,
	Trust,
	Trust_Failed,
	Looking,
	Magic,          // the wake settings: what should be so, what the button does, the button
	Magic_How,
	Magic_Do,
	Device,
	Device_How,
	Device_Do,
	Fast_Off,
	Fast_Off_How,
	Fast_Off_Do,
	Awake,
	Awake_How,
	Awake_Do,
	Changing,
	Set_Failed,     // %s = why
	Restart,
	Not_Admin,
	Look_Again,
	Adapter_Cable,
	Guide,
	// the agents to install (remote_pick.odin)
	Pick_Menu,
	Pick_Title,     // %s = host
	Pick_Do,
	Pick_Running,
	Pick_Waiting,
	Pick_Failed,    // %s = why
	Installed,
	Sign_In,
	Look_Failed,    // %s = why
	No_Admin,
	No_Wsl,
	No_Tool,        // %s = Node.js
	No_Route,
}

@(rodata)
REMOTE_SETUP_STRINGS := [Locale][Remote_Setup_Str]string{
	.EN = {
		.Menu        = "Set up…",
		.Title       = "Set up %s",
		.Connect     = "Connect",
		.Again       = "Try again",
		.Answers     = "Answers over SSH",
		.Answers_How = "Make sure the computer is on.",
		.Trusted     = "Trusted by this computer",
		.Trusted_How = "Run this once in a terminal and answer yes:",
		.Key         = "Accepts your SSH key",
		.Key_How     = "Add this computer's public key to .ssh/authorized_keys in your user folder there.",
		.Ready       = "Ready for sessions",
		.Agents      = "Has agents",
		.Installing  = "Installing %s…",
		.Install_Failed = "Couldn't install %s: %s",
		.Wake        = "Wake",
		.Wake_Missed = "No answer to Wake",
		.Missed_Home = "Check its network cable, and Wake on LAN in its BIOS. To wake it from elsewhere, choose Set up… and add your home address.",
		.Missed_Away = "At home, check its network cable, and Wake on LAN in its BIOS. Away from home, check that your router forwards UDP port %d to it.",
		.Mac         = "Network address (MAC)",
		.Mac_Find    = "Find",
		.Mac_Finding = "Looking…",
		.Mac_None    = "Not found. In Windows, run ipconfig /all and copy the Physical Address of the cable connection.",
		.Mac_Bad     = "That isn't a network address. It looks like 01-23-45-67-89-AB.",
		.Addr        = "Home address, to wake it from elsewhere (optional)",
		.Addr_Bad    = "Check the home address and the port.",
		.Port        = "Port",
		.Save        = "Save",
		.By_Hand     = "Check on the computer",
		.Bios        = "BIOS",
		.Bios_How    = "Turn on Wake on LAN.",
		.Adapter     = "Network",
		.Adapter_How = "Use a cable. In Device Manager, open the network adapter and, under Power Management, let it wake the computer.",
		.Fast        = "Fast startup",
		.Fast_How    = "Turn it off in Control Panel > Power Options > Choose what the power buttons do.",
		.Sleep       = "Sleep",
		.Sleep_How   = "Set it to Never when plugged in. Sessions pause while the computer sleeps.",
		.Router      = "Router",
		.Router_How  = "Forward UDP port %d to port 9 at your network's broadcast address. The guide shows how.",
		.Test        = "Test",
		.Test_How    = "Shut the computer down, then press Wake in Hosts.",
		.Copy        = "Copy",
		.New         = "Set up a Windows PC…",
		.New_Title   = "Set up a Windows PC",
		.Line_How    = "On a Windows PC, open PowerShell as administrator and run this line once.",
		.Line_Does   = "It makes these changes:",
		.Line_Server = "Adds OpenSSH Server from Windows and starts it whenever the PC starts",
		.Line_Firewall = "Lets computers on the same network connect to it, on port 22",
		.Line_Key    = "Lets this computer sign in to your account there with its SSH key",
		.Line_Says   = "Then it shows the name to connect to.",
		.No_Key      = "This computer has no SSH key to sign in with. Creating one adds a key without a passphrase.",
		.Make_Key    = "Create a key",
		.Key_Failed  = "Couldn't create a key. Run ssh-keygen in a terminal.",
		.Trust_How   = "Trust it if this matches the computer's fingerprint:",
		.Trust       = "Trust",
		.Trust_Failed = "Couldn't save it. Run this once in a terminal and answer yes:",
		.Looking     = "Looking…",
		.Magic       = "Network adapter listens for Wake",
		.Magic_How   = "Turns on Wake on Magic Packet in the adapter's driver settings.",
		.Magic_Do    = "Turn on",
		.Device      = "Network adapter may wake the PC",
		.Device_How  = "Turns on wake in the adapter's power settings.",
		.Device_Do   = "Allow",
		.Fast_Off    = "Fast startup is off",
		.Fast_Off_How = "With fast startup, many PCs don't wake after a shutdown. This turns it off for everyone who uses the PC.",
		.Fast_Off_Do = "Turn off",
		.Awake       = "Stays awake when plugged in",
		.Awake_How   = "Sets sleep to Never when plugged in. Sessions pause while the PC sleeps.",
		.Awake_Do    = "Never sleep",
		.Changing    = "Changing…",
		.Set_Failed  = "Couldn't change it: %s",
		.Restart     = "Restart the PC once before you try Wake.",
		.Not_Admin   = "Your account there isn't an administrator. On the PC, open PowerShell as administrator and run this line:",
		.Look_Again  = "Check again",
		.Adapter_Cable = "Use a cable.",
		.Guide       = "Open the guide",
		.Pick_Menu   = "Install agents…",
		.Pick_Title  = "Install agents on %s",
		.Pick_Do     = "Install",
		.Pick_Running = "Installing…",
		.Pick_Waiting = "Waiting…",
		.Pick_Failed = "Couldn't install: %s",
		.Installed   = "Installed",
		.Sign_In     = "Sign in…",
		.Look_Failed = "Couldn't check what's installed: %s",
		.No_Admin    = "Its installer needs an administrator",
		.No_Wsl      = "Runs on Windows only in WSL",
		.No_Tool     = "Needs %s on that computer",
		.No_Route    = "No installer for that system",
	},
	.ES = {
		.Menu        = "Configurar…",
		.Title       = "Configurar %s",
		.Connect     = "Conexión",
		.Again       = "Reintentar",
		.Answers     = "Responde por SSH",
		.Answers_How = "Comprueba que el equipo esté encendido.",
		.Trusted     = "Este equipo confía en él",
		.Trusted_How = "Ejecuta esto una vez en un terminal y responde yes:",
		.Key         = "Acepta tu clave SSH",
		.Key_How     = "Añade la clave pública de este equipo a .ssh/authorized_keys en tu carpeta de usuario allí.",
		.Ready       = "Listo para sesiones",
		.Agents      = "Tiene agentes",
		.Installing  = "Instalando %s…",
		.Install_Failed = "No se ha podido instalar %s: %s",
		.Wake        = "Encender",
		.Wake_Missed = "No ha respondido",
		.Missed_Home = "Revisa su cable de red y Wake on LAN en su BIOS. Para encenderlo desde fuera, elige Configurar… y añade la dirección de casa.",
		.Missed_Away = "En casa, revisa su cable de red y Wake on LAN en su BIOS. Fuera de casa, comprueba que el router redirige el puerto UDP %d al equipo.",
		.Mac         = "Dirección de red (MAC)",
		.Mac_Find    = "Buscar",
		.Mac_Finding = "Buscando…",
		.Mac_None    = "No encontrada. En Windows, ejecuta ipconfig /all y copia la dirección física de la conexión por cable.",
		.Mac_Bad     = "No es una dirección de red. Tiene este aspecto: 01-23-45-67-89-AB.",
		.Addr        = "Dirección de casa, para encenderlo desde fuera (opcional)",
		.Addr_Bad    = "Revisa la dirección de casa y el puerto.",
		.Port        = "Puerto",
		.Save        = "Guardar",
		.By_Hand     = "Comprueba en el equipo",
		.Bios        = "BIOS",
		.Bios_How    = "Activa Wake on LAN.",
		.Adapter     = "Red",
		.Adapter_How = "Usa un cable. En el Administrador de dispositivos, abre el adaptador de red y, en Administración de energía, permite que reactive el equipo.",
		.Fast        = "Inicio rápido",
		.Fast_How    = "Desactívalo en Panel de control > Opciones de energía > Elegir el comportamiento de los botones de inicio/apagado.",
		.Sleep       = "Suspensión",
		.Sleep_How   = "Ponla en Nunca con el equipo enchufado. Las sesiones se pausan mientras está suspendido.",
		.Router      = "Router",
		.Router_How  = "Redirige el puerto UDP %d al puerto 9 de la dirección de difusión de tu red. La guía explica cómo.",
		.Test        = "Prueba",
		.Test_How    = "Apaga el equipo y pulsa Encender en Hosts.",
		.Copy        = "Copiar",
		.New         = "Configurar un PC con Windows…",
		.New_Title   = "Configurar un PC con Windows",
		.Line_How    = "En un PC con Windows, abre PowerShell como administrador y ejecuta esta línea una vez.",
		.Line_Does   = "Hace estos cambios:",
		.Line_Server = "Añade Servidor de OpenSSH de Windows y lo inicia siempre que arranca el PC",
		.Line_Firewall = "Permite que los equipos de la misma red se conecten a él, por el puerto 22",
		.Line_Key    = "Permite que este equipo entre en tu cuenta con su clave SSH",
		.Line_Says   = "Al final muestra el nombre al que conectarse.",
		.No_Key      = "Este equipo no tiene una clave SSH con la que entrar. Al crearla se guarda sin contraseña.",
		.Make_Key    = "Crear una clave",
		.Key_Failed  = "No se ha podido crear una clave. Ejecuta ssh-keygen en un terminal.",
		.Trust_How   = "Confía en él si coincide con la huella del equipo:",
		.Trust       = "Confiar",
		.Trust_Failed = "No se ha podido guardar. Ejecuta esto una vez en un terminal y responde yes:",
		.Looking     = "Buscando…",
		.Magic       = "El adaptador de red espera la señal de encendido",
		.Magic_How   = "Activa Wake on Magic Packet en la configuración del controlador del adaptador.",
		.Magic_Do    = "Activar",
		.Device      = "El adaptador de red puede encender el PC",
		.Device_How  = "Activa la reactivación en la administración de energía del adaptador.",
		.Device_Do   = "Permitir",
		.Fast_Off    = "El inicio rápido está desactivado",
		.Fast_Off_How = "Con el inicio rápido, muchos PC no se encienden tras apagarlos. Se desactiva para todos los que usan el PC.",
		.Fast_Off_Do = "Desactivar",
		.Awake       = "No se suspende enchufado",
		.Awake_How   = "Pone la suspensión en Nunca con el PC enchufado. Las sesiones se pausan mientras está suspendido.",
		.Awake_Do    = "No suspender",
		.Changing    = "Cambiando…",
		.Set_Failed  = "No se ha podido cambiar: %s",
		.Restart     = "Reinicia el PC una vez antes de probar Encender.",
		.Not_Admin   = "Tu cuenta allí no es de administrador. En el PC, abre PowerShell como administrador y ejecuta esta línea:",
		.Look_Again  = "Comprobar de nuevo",
		.Adapter_Cable = "Usa un cable.",
		.Guide       = "Abrir la guía",
		.Pick_Menu   = "Instalar agentes…",
		.Pick_Title  = "Instalar agentes en %s",
		.Pick_Do     = "Instalar",
		.Pick_Running = "Instalando…",
		.Pick_Waiting = "En espera…",
		.Pick_Failed = "No se ha podido instalar: %s",
		.Installed   = "Instalado",
		.Sign_In     = "Iniciar sesión…",
		.Look_Failed = "No se ha podido comprobar qué hay instalado: %s",
		.No_Admin    = "Su instalador necesita un administrador",
		.No_Wsl      = "En Windows solo funciona en WSL",
		.No_Tool     = "Necesita %s en ese equipo",
		.No_Route    = "No hay instalador para ese sistema",
	},
	.ZH = {
		.Menu        = "设置…",
		.Title       = "设置 %s",
		.Connect     = "连接",
		.Again       = "重试",
		.Answers     = "可通过 SSH 访问",
		.Answers_How = "请确认电脑已开机。",
		.Trusted     = "已被这台电脑信任",
		.Trusted_How = "在终端中运行一次并回答 yes：",
		.Key         = "接受你的 SSH 密钥",
		.Key_How     = "将这台电脑的公钥添加到对方用户文件夹的 .ssh/authorized_keys。",
		.Ready       = "可以运行会话",
		.Agents      = "已有智能体",
		.Installing  = "正在安装 %s…",
		.Install_Failed = "无法安装 %s：%s",
		.Wake        = "唤醒",
		.Wake_Missed = "唤醒后没有响应",
		.Missed_Home = "请检查网线，以及 BIOS 中的 Wake on LAN。要从外面唤醒，请在“设置…”中添加家庭地址。",
		.Missed_Away = "在家时，请检查网线，以及 BIOS 中的 Wake on LAN。在外面时，请检查路由器是否将 UDP 端口 %d 转发到这台电脑。",
		.Mac         = "网络地址 (MAC)",
		.Mac_Find    = "查找",
		.Mac_Finding = "正在查找…",
		.Mac_None    = "未找到。在 Windows 中运行 ipconfig /all，复制有线连接的物理地址。",
		.Mac_Bad     = "这不是网络地址。格式类似 01-23-45-67-89-AB。",
		.Addr        = "家庭地址，用于从外部唤醒（可选）",
		.Addr_Bad    = "请检查家庭地址和端口。",
		.Port        = "端口",
		.Save        = "保存",
		.By_Hand     = "在电脑上检查",
		.Bios        = "BIOS",
		.Bios_How    = "开启 Wake on LAN。",
		.Adapter     = "网络",
		.Adapter_How = "使用网线。在设备管理器中打开网络适配器，在“电源管理”中允许它唤醒电脑。",
		.Fast        = "快速启动",
		.Fast_How    = "在“控制面板 > 电源选项 > 选择电源按钮的功能”中关闭。",
		.Sleep       = "睡眠",
		.Sleep_How   = "接通电源时设为“从不”。电脑睡眠时会话会暂停。",
		.Router      = "路由器",
		.Router_How  = "将 UDP 端口 %d 转发到你的网络广播地址的端口 9。指南中有说明。",
		.Test        = "测试",
		.Test_How    = "将电脑关机，然后在“主机”中点按“唤醒”。",
		.Copy        = "复制",
		.New         = "设置 Windows 电脑…",
		.New_Title   = "设置 Windows 电脑",
		.Line_How    = "在 Windows 电脑上，以管理员身份打开 PowerShell，运行一次这行命令。",
		.Line_Does   = "它会进行以下更改：",
		.Line_Server = "添加 Windows 自带的 OpenSSH 服务器，并随电脑启动",
		.Line_Firewall = "允许同一网络中的电脑通过端口 22 连接",
		.Line_Key    = "允许这台电脑用 SSH 密钥登录你在那里的账户",
		.Line_Says   = "完成后会显示要连接的名称。",
		.No_Key      = "这台电脑还没有可用于登录的 SSH 密钥。创建时会生成一个不带密码的密钥。",
		.Make_Key    = "创建密钥",
		.Key_Failed  = "无法创建密钥。请在终端中运行 ssh-keygen。",
		.Trust_How   = "如果与这台电脑的指纹一致，请信任它：",
		.Trust       = "信任",
		.Trust_Failed = "无法保存。请在终端中运行一次并回答 yes：",
		.Looking     = "正在查找…",
		.Magic       = "网络适配器会等待唤醒信号",
		.Magic_How   = "在网卡驱动设置中开启 Wake on Magic Packet。",
		.Magic_Do    = "开启",
		.Device      = "网络适配器可以唤醒电脑",
		.Device_How  = "在网卡的电源设置中允许唤醒。",
		.Device_Do   = "允许",
		.Fast_Off    = "快速启动已关闭",
		.Fast_Off_How = "开启快速启动时，许多电脑关机后无法唤醒。此更改对这台电脑的所有用户生效。",
		.Fast_Off_Do = "关闭",
		.Awake       = "接通电源时不睡眠",
		.Awake_How   = "接通电源时将睡眠设为“从不”。电脑睡眠时会话会暂停。",
		.Awake_Do    = "从不睡眠",
		.Changing    = "正在更改…",
		.Set_Failed  = "无法更改：%s",
		.Restart     = "使用唤醒前，请先重启一次电脑。",
		.Not_Admin   = "你在那里的账户不是管理员。请在电脑上以管理员身份打开 PowerShell，运行这行命令：",
		.Look_Again  = "重新检查",
		.Adapter_Cable = "使用网线。",
		.Guide       = "打开指南",
		.Pick_Menu   = "安装智能体…",
		.Pick_Title  = "在 %s 上安装智能体",
		.Pick_Do     = "安装",
		.Pick_Running = "正在安装…",
		.Pick_Waiting = "等待中…",
		.Pick_Failed = "无法安装：%s",
		.Installed   = "已安装",
		.Sign_In     = "登录…",
		.Look_Failed = "无法检查已安装的内容：%s",
		.No_Admin    = "安装程序需要管理员权限",
		.No_Wsl      = "在 Windows 上只能在 WSL 中运行",
		.No_Tool     = "那台电脑需要 %s",
		.No_Route    = "没有适用于该系统的安装程序",
	},
	.JA = {
		.Menu          = "設定…",
		.Title         = "%s を設定",
		.Connect       = "接続",
		.Again         = "再試行",
		.Answers       = "SSH で応答あり",
		.Answers_How   = "コンピュータの電源が入っていることを確認してください。",
		.Trusted       = "このコンピュータから信頼済み",
		.Trusted_How   = "ターミナルで一度実行し、yes と入力してください：",
		.Key           = "SSH キーを受け入れ済み",
		.Key_How       = "このコンピュータの公開鍵を、接続先ユーザーフォルダの .ssh/authorized_keys に追加してください。",
		.Ready         = "セッション実行可能",
		.Agents        = "エージェントあり",
		.Installing    = "%s をインストール中…",
		.Install_Failed = "%s をインストールできませんでした：%s",
		.Wake          = "起動",
		.Wake_Missed   = "起動の応答がありません",
		.Missed_Home   = "LAN ケーブルと BIOS の Wake on LAN を確認してください。外出先から起動するには、「設定…」で自宅アドレスを追加してください。",
		.Missed_Away   = "自宅では LAN ケーブルと BIOS の Wake on LAN を確認してください。外出先からはルーターが UDP ポート %d をこのコンピュータへ転送しているか確認してください。",
		.Mac           = "ネットワークアドレス (MAC)",
		.Mac_Find      = "検索",
		.Mac_Finding   = "検索中…",
		.Mac_None      = "見つかりませんでした。Windows で ipconfig /all を実行し、有線接続の物理アドレスをコピーしてください。",
		.Mac_Bad       = "ネットワークアドレスではありません。01-23-45-67-89-AB のような形式です。",
		.Addr          = "自宅アドレス（外出先から起動する場合・任意）",
		.Addr_Bad      = "自宅アドレスとポートを確認してください。",
		.Port          = "ポート",
		.Save          = "保存",
		.By_Hand       = "コンピュータ側で確認",
		.Bios          = "BIOS",
		.Bios_How      = "Wake on LAN をオンにしてください。",
		.Adapter       = "ネットワーク",
		.Adapter_How   = "有線 LAN を使用してください。デバイスマネージャーでネットワークアダプターを開き、「電源の管理」でコンピュータのスタンバイ解除を許可してください。",
		.Fast          = "高速スタートアップ",
		.Fast_How      = "コントロールパネル > 電源オプション > 電源ボタンの動作を選択する でオフにしてください。",
		.Sleep         = "スリープ",
		.Sleep_How     = "電源接続時のスリープを「なし」にしてください。スリープ中はセッションが一時停止します。",
		.Router        = "ルーター",
		.Router_How    = "UDP ポート %d をネットワークのブロードキャストアドレスのポート 9 へ転送してください。手順はガイドを参照してください。",
		.Test          = "テスト",
		.Test_How      = "コンピュータをシャットダウンし、「ホスト」で「起動」を押してください。",
		.Copy          = "コピー",
		.New           = "Windows PC を設定…",
		.New_Title     = "Windows PC を設定",
		.Line_How      = "Windows PC で管理者として PowerShell を開き、このコマンドを 1 回実行してください。",
		.Line_Does     = "次の変更を行います：",
		.Line_Server   = "Windows の OpenSSH サーバーを追加し、PC の起動時に自動起動します",
		.Line_Firewall = "同じネットワーク上のコンピュータからのポート 22 接続を許可します",
		.Line_Key      = "このコンピュータの SSH キーでアカウントにサインインできるようにします",
		.Line_Says     = "完了すると接続先のホスト名が表示されます。",
		.No_Key        = "このコンピュータにはサインイン用の SSH キーがありません。作成するとパスフレーズなしのキーが追加されます。",
		.Make_Key      = "キーを作成",
		.Key_Failed    = "キーを作成できませんでした。ターミナルで ssh-keygen を実行してください。",
		.Trust_How     = "このコンピュータのフィンガープリントと一致する場合は信頼してください：",
		.Trust         = "信頼",
		.Trust_Failed  = "保存できませんでした。ターミナルで一度実行し、yes と入力してください：",
		.Looking       = "確認中…",
		.Magic         = "ネットワークアダプターが起動信号を待機",
		.Magic_How     = "アダプターのドライバー設定で Wake on Magic Packet をオンにします。",
		.Magic_Do      = "オンにする",
		.Device        = "ネットワークアダプターによる PC 起動を許可",
		.Device_How    = "アダプターの電源設定でウェイクをオンにします。",
		.Device_Do     = "許可",
		.Fast_Off      = "高速スタートアップがオフ",
		.Fast_Off_How  = "高速スタートアップがオンだと、シャットダウン後に起動できない PC が多くあります。この PC の全ユーザーに対してオフにします。",
		.Fast_Off_Do   = "オフにする",
		.Awake         = "電源接続時にスリープしない",
		.Awake_How     = "電源接続時のスリープを「なし」にします。PC のスリープ中はセッションが一時停止します。",
		.Awake_Do      = "スリープしない",
		.Changing      = "変更中…",
		.Set_Failed    = "変更できませんでした：%s",
		.Restart       = "起動を試す前に、PC を一度再起動してください。",
		.Not_Admin     = "接続先アカウントが管理者ではありません。PC で管理者として PowerShell を開き、このコマンドを実行してください：",
		.Look_Again    = "再確認",
		.Adapter_Cable = "有線 LAN を使用してください。",
		.Guide         = "ガイドを開く",
		.Pick_Menu     = "エージェントをインストール…",
		.Pick_Title    = "%s にエージェントをインストール",
		.Pick_Do       = "インストール",
		.Pick_Running  = "インストール中…",
		.Pick_Waiting  = "待機中…",
		.Pick_Failed   = "インストールできませんでした：%s",
		.Installed     = "インストール済み",
		.Sign_In       = "サインイン…",
		.Look_Failed   = "インストール状況を確認できませんでした：%s",
		.No_Admin      = "インストーラーには管理者権限が必要です",
		.No_Wsl        = "Windows では WSL 内でのみ動作します",
		.No_Tool       = "接続先に %s が必要です",
		.No_Route      = "このシステム向けのインストーラーがありません",
	},
	.KO = {
		.Menu          = "설정…",
		.Title         = "%s 설정",
		.Connect       = "연결",
		.Again         = "다시 시도",
		.Answers       = "SSH로 응답함",
		.Answers_How   = "컴퓨터가 켜져 있는지 확인하세요.",
		.Trusted       = "이 컴퓨터에서 신뢰함",
		.Trusted_How   = "터미널에서 한 번 실행하고 yes를 입력하세요:",
		.Key           = "SSH 키 수락함",
		.Key_How       = "이 컴퓨터의 공개 키를 대상 사용자 폴더의 .ssh/authorized_keys에 추가하세요.",
		.Ready         = "세션 준비 완료",
		.Agents        = "에이전트 설치됨",
		.Installing    = "%s 설치 중…",
		.Install_Failed = "%s 설치 실패: %s",
		.Wake          = "깨우기",
		.Wake_Missed   = "깨우기 응답 없음",
		.Missed_Home   = "네트워크 케이블과 BIOS의 Wake on LAN 설정을 확인하세요. 외부에서 깨우려면 설정…에서 집 주소를 추가하세요.",
		.Missed_Away   = "집에서는 네트워크 케이블과 BIOS의 Wake on LAN을 확인하세요. 외부에서는 공유기가 UDP 포트 %d을(를) 이 컴퓨터로 전달하는지 확인하세요.",
		.Mac           = "네트워크 주소 (MAC)",
		.Mac_Find      = "찾기",
		.Mac_Finding   = "찾는 중…",
		.Mac_None      = "찾을 수 없습니다. Windows에서 ipconfig /all을 실행해 유선 연결의 물리적 주소를 복사하세요.",
		.Mac_Bad       = "올바른 네트워크 주소가 아닙니다. 01-23-45-67-89-AB 형식이어야 합니다.",
		.Addr          = "외부에서 깨우기 위한 집 주소 (선택)",
		.Addr_Bad      = "집 주소와 포트를 확인하세요.",
		.Port          = "포트",
		.Save          = "저장",
		.By_Hand       = "컴퓨터에서 확인",
		.Bios          = "BIOS",
		.Bios_How      = "Wake on LAN을 켜세요.",
		.Adapter       = "네트워크",
		.Adapter_How   = "유선 케이블을 사용하세요. 장치 관리자에서 네트워크 어댑터를 열고 전원 관리에서 컴퓨터 깨우기를 허용하세요.",
		.Fast          = "빠른 시작",
		.Fast_How      = "제어판 > 전원 옵션 > 전원 단추 작동 설정에서 끄세요.",
		.Sleep         = "절전",
		.Sleep_How     = "전원 연결 시 절전을 '안 함'으로 설정하세요. 컴퓨터가 절전 모드에 들어가면 세션이 일시 중지됩니다.",
		.Router        = "공유기",
		.Router_How    = "UDP 포트 %d을(를) 네트워크 브로드캐스트 주소의 포트 9로 전달하세요. 자세한 방법은 가이드를 참고하세요.",
		.Test          = "테스트",
		.Test_How      = "컴퓨터를 끈 다음 호스트에서 깨우기를 누르세요.",
		.Copy          = "복사",
		.New           = "Windows PC 설정…",
		.New_Title     = "Windows PC 설정",
		.Line_How      = "Windows PC에서 관리자 권한으로 PowerShell을 열어 이 명령을 한 번 실행하세요.",
		.Line_Does     = "다음과 같이 변경됩니다:",
		.Line_Server   = "Windows의 OpenSSH 서버를 추가하고 PC가 시작될 때마다 실행합니다",
		.Line_Firewall = "같은 네트워크의 컴퓨터가 포트 22로 연결할 수 있도록 허용합니다",
		.Line_Key      = "이 컴퓨터가 SSH 키로 해당 계정에 로그인할 수 있게 합니다",
		.Line_Says     = "완료되면 연결할 이름이 표시됩니다.",
		.No_Key        = "이 컴퓨터에 로그인용 SSH 키가 없습니다. 새로 만들면 암호 없는 키가 추가됩니다.",
		.Make_Key      = "키 만들기",
		.Key_Failed    = "키를 만들지 못했습니다. 터미널에서 ssh-keygen을 실행하세요.",
		.Trust_How     = "컴퓨터의 지문과 일치하면 신뢰하세요:",
		.Trust         = "신뢰",
		.Trust_Failed  = "저장하지 못했습니다. 터미널에서 한 번 실행하고 yes를 입력하세요:",
		.Looking       = "확인 중…",
		.Magic         = "네트워크 어댑터가 깨우기 신호 대기",
		.Magic_How     = "어댑터 드라이버 설정에서 Wake on Magic Packet을 켭니다.",
		.Magic_Do      = "켜기",
		.Device        = "네트워크 어댑터가 PC를 깨울 수 있음",
		.Device_How    = "어댑터의 전원 설정에서 깨우기를 켭니다.",
		.Device_Do     = "허용",
		.Fast_Off      = "빠른 시작 꺼짐",
		.Fast_Off_How  = "빠른 시작이 켜져 있으면 종료 후 깨어나지 않는 PC가 많습니다. 이 PC의 모든 사용자에 대해 끕니다.",
		.Fast_Off_Do   = "끄기",
		.Awake         = "전원 연결 시 절전 안 함",
		.Awake_How     = "전원 연결 시 절전을 '안 함'으로 설정합니다. PC가 절전 모드에 들어가면 세션이 일시 중지됩니다.",
		.Awake_Do      = "절전 안 함",
		.Changing      = "변경 중…",
		.Set_Failed    = "변경하지 못했습니다: %s",
		.Restart       = "깨우기를 테스트하기 전에 PC를 한 번 재시작하세요.",
		.Not_Admin     = "해당 계정에 관리자 권한이 없습니다. PC에서 관리자 권한으로 PowerShell을 열어 이 명령을 실행하세요:",
		.Look_Again    = "다시 확인",
		.Adapter_Cable = "유선 케이블을 사용하세요.",
		.Guide         = "가이드 열기",
		.Pick_Menu     = "에이전트 설치…",
		.Pick_Title    = "%s에 에이전트 설치",
		.Pick_Do       = "설치",
		.Pick_Running  = "설치 중…",
		.Pick_Waiting  = "대기 중…",
		.Pick_Failed   = "설치하지 못했습니다: %s",
		.Installed     = "설치됨",
		.Sign_In       = "로그인…",
		.Look_Failed   = "설치 상태를 확인하지 못했습니다: %s",
		.No_Admin      = "설치 프로그램에 관리자 권한이 필요합니다",
		.No_Wsl        = "Windows에서는 WSL에서만 실행됩니다",
		.No_Tool       = "해당 컴퓨터에 %s 설치가 필요합니다",
		.No_Route      = "이 시스템용 설치 프로그램이 없습니다",
	},
}

rstr :: proc(loc: Locale, id: Remote_Setup_Str) -> string {
	return REMOTE_SETUP_STRINGS[loc][id]
}

// ── What Diri can check ──────────────────────────────────────────────────────

Remote_Setup_Step :: enum u8 {
	Answers,
	Trusted,
	Key,
	Ready,
	Agents,
	Done,
}

// The first step that isn't done. `stuck`: something said so; without it the link is still trying.
remote_setup_step :: proc(online: bool, stats: Remote_Stats, err: string) -> (at: Remote_Setup_Step, stuck: bool) {
	if online {
		if !stats.have || !stats.h.agents_ready do return .Agents, false
		if len(strings.trim_space(stats.h.agents)) == 0 do return .Agents, true
		return .Done, false
	}
	if len(err) == 0 do return .Answers, false
	has :: proc(s: string, any_of: ..string) -> bool {
		for a in any_of do if strings.contains(s, a) do return true
		return false
	}
	if has(err, "Host key verification failed", "host key is known for", "REMOTE HOST IDENTIFICATION", "@@@@") do return .Trusted, true
	if has(err, "Permission denied", "Too many authentication failures") do return .Key, true
	// ssh itself, about the way there. Everything else was said after it was let in.
	for p in ([]string{"ssh: ", "Connection ", "kex_exchange", "banner exchange", "Timeout", "ssh connection failed", "could not start ssh", "invalid host name"}) {
		if strings.has_prefix(err, p) do return .Answers, true
	}
	return .Ready, true
}

// ── Finding the network address ──────────────────────────────────────────────

// The adapter the host reaches the network through. No single quotes: it goes inside them.
@(private = "file")
MAC_SCRIPT :: `if [ -d /sys/class/net ]; then i=$(ip route show default 2>/dev/null | sed -n "s/.* dev \([^ ]*\).*/\1/p" | head -1); cat "/sys/class/net/$i/address"; else i=$(route -n get default 2>/dev/null | sed -n "s/.*interface: //p"); ifconfig "$i" | sed -n "s/.*ether //p"; fi`

// The line about `ip` in what `arp` prints, on macOS and on Windows, or in /proc/net/arp.
remote_neighbour_mac :: proc(table, ip: string) -> (mac: Wake_Mac, ok: bool) {
	if len(ip) == 0 do return
	rest := table
	for line in strings.split_lines_iterator(&rest) {
		here := false
		for word in strings.fields(line, context.temp_allocator) {
			if strings.trim(word, "()") == ip {
				here = true
			} else if here && strings.index_any(word, ":-") > 0 {
				if m, mok := wake_parse_mac(word); mok do return m, true
			}
		}
	}
	return
}

@(private = "file")
first_mac :: proc(out: string) -> (mac: Wake_Mac, ok: bool) {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if m, mok := wake_parse_mac(line); mok do return m, true
	}
	return
}

// The HostName line of `ssh -G`: what the user's ssh settings make of the name.
remote_ssh_hostname :: proc(out: string) -> string {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "hostname ") do return strings.trim_space(line[len("hostname "):])
	}
	return ""
}

foreign import setup_platform { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign setup_platform { // daemon_posix.c, daemon_win32.c
	// `host` looked up (may wait): its IPv4 address as text in `out`. 0 = none.
	diri_host_ip4 :: proc(host: cstring, out: [^]u8, cap: i32) -> i32 ---
}

// Background thread.
remote_find_mac :: proc(host: string, online: bool, host_os := "") -> (mac: Wake_Mac, ok: bool) {
	if !remote_valid_target(host) do return
	if online {
		if host_os == "windows" {
			// Known Windows host: skip the Unix sh probe and ask PowerShell directly (saves 1 SSH RTT).
			out, _, ran := phone_run(remote_ssh_argv(host, remote_windows_command(remote_windows_mac_script())), "", 1 << 16, 30_000)
			if mac, ok = first_mac(ran ? out : ""); ok do return
		} else {
			errs: string
			out, code, ran := phone_run(remote_ssh_argv(host, fmt.tprintf(`exec /bin/sh -c '%s'`, MAC_SCRIPT)), "", 1 << 16, 20_000, nil, &errs)
			if ran && (code == 0 || remote_ssh_let_in(code, remote_ssh_words(errs))) {
				if mac, ok = first_mac(out); ok do return
				// Only fall back to PowerShell when the host OS is not already known to be Unix.
				if host_os != "linux" && host_os != "darwin" {
					out, _, ran = phone_run(remote_ssh_argv(host, remote_windows_command(remote_windows_mac_script())), "", 1 << 16, 30_000)
					if mac, ok = first_mac(ran ? out : ""); ok do return
				}
			}
		}
	}
	ssh := len(g_remote_cfg.ssh_path) > 0 ? g_remote_cfg.ssh_path : SSH_BIN
	out, code, ran := phone_run({ssh, "-G", "--", host}, "", 1 << 16, 10_000)
	name := ran && code == 0 ? remote_ssh_hostname(out) : ""
	if len(name) == 0 do return
	buf: [64]u8
	n := diri_host_ip4(strings.clone_to_cstring(name, context.temp_allocator), raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return
	ip := string(buf[:n])
	when ODIN_OS == .Linux {
		table, err := os.read_entire_file_from_path("/proc/net/arp", context.temp_allocator)
		if err != nil do return
		return remote_neighbour_mac(string(table), ip)
	} else {
		arp := ODIN_OS == .Windows ? "arp.exe" : "/usr/sbin/arp"
		args := []string{arp, "-a", "-n"}
		out, _, ran = phone_run(ODIN_OS == .Windows ? args[:2] : args, "", 1 << 20, 10_000)
		return remote_neighbour_mac(ran ? out : "", ip)
	}
}

@(private = "file")
Find_Job :: struct {
	host:    string,
	host_os: string,
	online:  bool,
	mac:     Wake_Mac,
	ok:      bool,
}

@(private = "file")
find_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Find_Job)(p)
	j.mac, j.ok = remote_find_mac(j.host, j.online, j.host_os)
	free_all(context.temp_allocator)
}

@(private = "file")
find_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Find_Job)(p)
	defer {
		delete(j.host)
		delete(j.host_os)
		free(j)
	}
	remote_setup_found(j.host, j.mac, j.ok)
	diri_os_request_render()
}

// What was found is saved at once: there is nothing to decide about it.
remote_setup_found :: proc(host: string, mac: Wake_Mac, ok: bool) {
	u := &g_rsetup
	if !u.open || remote_setup_host() != host do return // the page is gone, or another host's
	u.finding = false
	if !ok {
		u.note = .Mac_None
		return
	}
	set_field(.Mac, wake_mac_string(mac, context.temp_allocator))
	_ = remote_setup_save()
}

// ── The page ─────────────────────────────────────────────────────────────────

Remote_Setup_Field :: enum u8 {Mac, Addr, Port}

Remote_Setup_Copy :: enum u8 {
	Ssh,  // `ssh host`
	Line, // for a Windows PC that doesn't answer yet
	Fix,  // its wake settings, for an administrator there
}

Remote_Setup_Know :: enum u8 {Not_Asked, Asking, Yes, No}

Remote_Setup_Page :: struct {
	open:     bool,
	host_buf: [128]u8,
	host_len: int,
	focus:    Maybe(Remote_Setup_Field),
	finding:  bool,
	note:     Maybe(Remote_Setup_Str), // under the fields, until the next change
	copied_t: f32,
	copied:   Remote_Setup_Copy,
	// Windows
	key_is:   Remote_Setup_Know, // this computer's public key
	key_buf:  [1600]u8,
	key_len:  int,
	key_bad:  bool, // it couldn't be made
	hkey_is:  Remote_Setup_Know, // the host's line for known_hosts
	hkey_buf: [512]u8,
	hkey_len: int,
	hkey_bad: bool, // it couldn't be saved
	facts_is: Remote_Setup_Know, // its wake settings
	facts:    Remote_Wake_Facts,
	setting:  Maybe(Remote_Wake_Setting), // being changed
	set_bad:  Maybe(Remote_Wake_Setting), // why not is in set_err
	set_err:  [300]u8,
	set_errn: int,
	restart:  bool, // a change waits for it
	// what was drawn
	field_r:  [Remote_Setup_Field]Rect,
	find_r:   Rect,
	save_r:   Rect,
	copy_r:   [Remote_Setup_Copy]Rect,
	again_r:  Rect,
	make_r:   Rect, // Create a key
	trust_r:  Rect,
	set_r:    [Remote_Wake_Setting]Rect,
	look_r:   Rect,
	guide_r:  Rect,
	add_r:    Rect, // Connect a host…
	picks_r:  Rect, // Install agents…
	// the pick list (remote_pick.odin)
	pick:        bool,
	pick_direct: bool, // opened from the list of hosts
	seen_is:     Remote_Setup_Know,
	seen:        Host_Agents_Seen,
	ticked:      Host_Agent_Set,
	pick_r:      [64]Rect,
	login_r:     [64]Rect,
	pick_do_r:   Rect,
}

g_rsetup: Remote_Setup_Page
g_rsetup_fields: [Remote_Setup_Field]Text_Field // apart: too big to be copied with the page

// Derived strings cached across frames (apart from Remote_Setup_Page to avoid large struct copies).
@(private = "file")
g_rsetup_cache: struct {
	open_key_buf:  [1600]u8,
	open_key_len:  int,
	open_line_buf: [4096]u8,
	open_line_len: int,
	wake_settings: [Remote_Wake_Setting]Remote_Wake_Fact,
	wake_valid:    bool,
	wake_line_buf: [2048]u8,
	wake_line_len: int,
	hkey_src_buf:  [512]u8,
	hkey_src_len:  int,
	hkey_fp_buf:   [64]u8,
	hkey_fp_len:   int,
}

@(private = "file")
cached_open_line :: proc(key: string) -> string {
	c := &g_rsetup_cache
	if c.open_line_len > 0 && c.open_key_len == len(key) && string(c.open_key_buf[:c.open_key_len]) == key {
		return string(c.open_line_buf[:c.open_line_len])
	}
	s := remote_windows_open_line(key)
	if len(key) <= len(c.open_key_buf) && len(s) <= len(c.open_line_buf) {
		c.open_key_len = copy(c.open_key_buf[:], key)
		c.open_line_len = copy(c.open_line_buf[:], s)
		return string(c.open_line_buf[:c.open_line_len])
	}
	c.open_line_len = 0
	return s
}

@(private = "file")
cached_wake_line :: proc(f: Remote_Wake_Facts) -> string {
	c := &g_rsetup_cache
	if c.wake_valid && c.wake_settings == f.settings {
		return string(c.wake_line_buf[:c.wake_line_len])
	}
	s := remote_windows_wake_line(f)
	if len(s) <= len(c.wake_line_buf) {
		c.wake_settings = f.settings
		c.wake_line_len = copy(c.wake_line_buf[:], s)
		c.wake_valid = true
		return string(c.wake_line_buf[:c.wake_line_len])
	}
	c.wake_valid = false
	return s
}

@(private = "file")
cached_host_fingerprint :: proc(hkey: string) -> string {
	c := &g_rsetup_cache
	if c.hkey_fp_len > 0 && c.hkey_src_len == len(hkey) && string(c.hkey_src_buf[:c.hkey_src_len]) == hkey {
		return string(c.hkey_fp_buf[:c.hkey_fp_len])
	}
	fp := remote_fingerprint(hkey)
	if len(hkey) <= len(c.hkey_src_buf) && len(fp) <= len(c.hkey_fp_buf) {
		c.hkey_src_len = copy(c.hkey_src_buf[:], hkey)
		c.hkey_fp_len = copy(c.hkey_fp_buf[:], fp)
		return string(c.hkey_fp_buf[:c.hkey_fp_len])
	}
	c.hkey_fp_len = 0
	return fp
}

remote_setup_host :: proc() -> string {
	return string(g_rsetup.host_buf[:g_rsetup.host_len])
}

remote_setup_title :: proc(loc: Locale) -> string {
	if !g_rsetup.open do return ""
	if g_rsetup.host_len == 0 do return rstr(loc, .New_Title)
	name := remote_setup_host()
	if privacy_mode_active() do name = fmt.tprintf("Host %d", remote_host_index(name) + 1)
	if g_rsetup.pick do return remote_pick_title(loc, name)
	return fmt.tprintf(rstr(loc, .Title), name)
}

@(private = "file")
set_field :: proc(f: Remote_Setup_Field, s: string) {
	field_clear(&g_rsetup_fields[f])
	if len(s) > 0 do _ = field_append_text(&g_rsetup_fields[f], s)
}

@(private = "file")
typed :: proc(f: Remote_Setup_Field) -> string {
	return strings.trim_space(field_str(&g_rsetup_fields[f]))
}

@(private = "file")
port_text :: proc(port: int) -> string {
	return port > 0 ? fmt.tprintf("%d", port) : ""
}

remote_setup_open :: proc(app: ^App_State, hi: int) {
	if hi < 0 || hi >= len(g_remote.hosts) do return
	u := &g_rsetup
	u^ = {open = true}
	h := &g_remote.hosts[hi]
	u.host_len = copy(u.host_buf[:], h.name)
	set_field(.Mac, h.mac)
	set_field(.Addr, h.wake_addr)
	set_field(.Port, port_text(h.wake_port))
	app.settings_scroll.offset = 0
}

// For a PC that isn't a host yet.
remote_setup_open_new :: proc(app: ^App_State) {
	g_rsetup = {open = true}
	app.settings_scroll.offset = 0
}

remote_setup_close :: proc(app: ^App_State) {
	if g_rsetup.pick {
		remote_pick_close(app)
		return
	}
	g_rsetup.open = false
	app.settings_scroll.offset = 0
}

remote_setup_changed :: proc() -> bool {
	hi := remote_host_index(remote_setup_host())
	if hi < 0 do return false
	h := &g_remote.hosts[hi]
	return typed(.Mac) != h.mac || typed(.Addr) != h.wake_addr || typed(.Port) != port_text(h.wake_port)
}

remote_setup_save :: proc() -> bool {
	u := &g_rsetup
	hi := remote_host_index(remote_setup_host())
	if hi < 0 do return false
	u.note = nil
	if _, ok := wake_parse_mac(typed(.Mac)); !ok && (len(typed(.Mac)) > 0 || len(typed(.Addr)) > 0) {
		u.note = .Mac_Bad
		u.focus = .Mac
		return false
	}
	port, pok := 0, true
	if len(typed(.Port)) > 0 {
		port, pok = strconv.parse_int(typed(.Port), 10)
		pok &&= port > 0
	}
	if !pok || !remote_host_set_wake(hi, typed(.Mac), typed(.Addr), port) {
		u.note = .Addr_Bad
		u.focus = .Addr
		return false
	}
	set_field(.Mac, g_remote.hosts[hi].mac) // as it is kept
	return true
}

// Asks for what the page needs to know, once. A test without an ssh of its own never runs the real one.
@(private = "file")
want :: proc(know: ^Remote_Setup_Know, what: Remote_Setup_Ask) {
	if know^ != .Not_Asked do return
	if g_remote.no_persist && len(g_remote_cfg.ssh_path) == 0 {
		know^ = .No
		return
	}
	know^ = .Asking
	remote_setup_ask(what, remote_setup_host())
}

// Main thread: an answer, if the page still is that host's.
remote_setup_answered :: proc(a: ^Remote_Setup_Answer) {
	u := &g_rsetup
	if !u.open || remote_setup_host() != a.host do return
	switch a.what {
	case .Key, .Make_Key:
		u.key_len = copy(u.key_buf[:], a.text)
		u.key_is = a.ok && len(a.text) <= len(u.key_buf) ? .Yes : .No
		u.key_bad = a.what == .Make_Key && !a.ok
	case .Host_Key:
		u.hkey_len = copy(u.hkey_buf[:], a.text)
		u.hkey_is = a.ok && len(a.text) <= len(u.hkey_buf) ? .Yes : .No
	case .Trust:
		u.hkey_is = .No // used
		u.hkey_bad = !a.ok
		if cn := remote_host_conn(a.host); cn != nil && a.ok do remote_conn_kick(cn)
	case .Agents:
		u.seen, u.seen_is = a.seen, a.ok ? .Yes : .No
		u.set_errn = copy(u.set_err[:], a.text)
	case .Settings:
		set, changed := a.set.?
		if changed do u.setting = nil
		if a.ok {
			u.facts, u.facts_is = a.facts, .Yes
		} else if !changed {
			u.facts_is = .No
		}
		u.set_bad, u.set_errn = nil, 0
		if changed && len(a.text) > 0 {
			u.set_bad = set
			n := min(len(a.text), len(u.set_err))
			for n < len(a.text) && n > 0 && a.text[n] & 0xc0 == 0x80 do n -= 1 // not inside a letter
			u.set_errn = copy(u.set_err[:], a.text[:n])
		} else if changed && set == .Magic {
			u.restart = true
		}
		hi := remote_host_index(a.host)
		if a.facts.mac != {} && hi >= 0 && len(g_remote.hosts[hi].mac) == 0 && len(typed(.Mac)) == 0 {
			h := &g_remote.hosts[hi]
			addr := strings.clone(h.wake_addr, context.temp_allocator)
			if remote_host_set_wake(hi, wake_mac_string(a.facts.mac, context.temp_allocator), addr, h.wake_port) do set_field(.Mac, h.mac)
		}
	}
}

// A line of text to copy, in one row.
@(private = "file")
copy_box :: proc(dl: ^Draw_List, which: Remote_Setup_Copy, text: string, x, y, w: f32, th: ^Theme, loc: Locale, live: bool, mx, my: f32) -> f32 {
	u := &g_rsetup
	// 11.5pt Mono glyphs are ~6.9px wide (>4px even for narrow glyphs): a long script always fills `w`
	// and only its visible prefix ever reaches `draw_text_ellipsized`.
	vis := text
	max_chars := max(128, int(w / 4.0) + 32)
	box_w := w
	if len(text) > max_chars {
		cut := max_chars
		for cut < len(text) && (text[cut] & 0xc0) == 0x80 do cut += 1
		vis = text[:cut]
	} else {
		box_w = min(w, measure_text(text, 11.5, .Mono) + 40)
	}
	r := Rect{x, y, box_w, 28}
	u.copy_r[which] = r
	hov := live && rect_contains(r, mx, my)
	copied := u.copied_t > 0 && u.copied == which
	draw_rect(dl, r, hov ? th.hover_fill : Color{0, 0, 0, 0}, 7.0, hov ? th.border_strong : th.border, 1.0)
	draw_text_ellipsized(dl, vis, r.x + 10, r, r.w - 36, 11.5, th.text, .Mono)
	draw_ui_icon(dl, copied ? .Check : .Copy_01, r.x + r.w - 15, r.y + 14, 12.0, hov || copied ? th.text : th.text_muted)
	tip_hov(hov, r, rstr(loc, .Copy), "", 9640 + int(which))
	return y + 28
}

// What gets a Windows PC to answer: what will change there, then the line.
@(private = "file")
draw_line :: proc(dl: ^Draw_List, x, top, w: f32, th: ^Theme, loc: Locale, live: bool, mx, my: f32) -> (y: f32) {
	u := &g_rsetup
	want(&u.key_is, .Key)
	y = top
	if u.key_is == .No {
		y += draw_text_wrapped(dl, rstr(loc, u.key_bad ? .Key_Failed : .No_Key), x, y, w, 12.5, 18, u.key_bad ? sbg_failed_color(th) : th.text_secondary) + 6
		if u.key_bad do return
		l := rstr(loc, .Make_Key)
		u.make_r = Rect{x, y, measure_text(l, 12.5, .Regular) + 28, 30}
		draw_ff_button(dl, u.make_r, l, .Outline, th, .Compact, live && rect_contains(u.make_r, mx, my), false, false)
		return y + 34
	}
	y += draw_text_wrapped(dl, rstr(loc, .Line_How), x, y, w, 12.5, 18, th.text_secondary) + 6
	y += draw_text_wrapped(dl, rstr(loc, .Line_Does), x, y, w, 12.5, 18, th.text_secondary) + 2
	for k in ([]Remote_Setup_Str{.Line_Server, .Line_Firewall, .Line_Key}) {
		draw_rect(dl, Rect{x + 3, y + 7, 4, 4}, th.text_muted, 2.0)
		y += draw_text_wrapped(dl, rstr(loc, k), x + 16, y, w - 16, 12.5, 18, th.text_secondary) + 2
	}
	y += 6
	if u.key_is == .Yes {
		y = copy_box(dl, .Line, cached_open_line(string(u.key_buf[:u.key_len])), x, y, w, th, loc, live, mx, my) + 6
	} else {
		draw_text_ellipsized(dl, rstr(loc, .Looking), x, Rect{x, y, w, 28}, w, 12.5, th.text_muted, .Regular)
		y += 34
	}
	y += draw_text_wrapped(dl, rstr(loc, .Line_Says), x, y, w, 12.5, 18, th.text_secondary)
	return
}

@(private = "file", rodata)
SETTING_STRS := [Remote_Wake_Setting][3]Remote_Setup_Str{
	.Magic  = {.Magic, .Magic_How, .Magic_Do},
	.Device = {.Device, .Device_How, .Device_Do},
	.Fast   = {.Fast_Off, .Fast_Off_How, .Fast_Off_Do},
	.Sleep  = {.Awake, .Awake_How, .Awake_Do},
}

// A connected Windows PC's wake settings: the ones that are right, and a button under each that isn't.
@(private = "file")
draw_settings :: proc(dl: ^Draw_List, px, top, pw, tx: f32, th: ^Theme, loc: Locale, live: bool, mx, my: f32) -> (y: f32) {
	u := &g_rsetup
	y = top
	wrong := false
	for s in Remote_Wake_Setting {
		is := u.facts.settings[s]
		if is == .Unknown do continue // under "Check on the computer"
		strs := SETTING_STRS[s]
		if is == .Right {
			draw_check_icon(dl, px + 7, y + 11, th.text_secondary)
		} else {
			draw_rect(dl, Rect{px + 2, y + 6, 10, 10}, Color{0, 0, 0, 0}, 5.0, th.text_secondary, 1.0)
		}
		draw_text_ellipsized(dl, rstr(loc, strs[0]), px + tx, Rect{px + tx, y, pw - tx, 22}, pw - tx, 13.0, th.text, .Regular)
		y += 24
		if is == .Right do continue
		wrong = true
		y += draw_text_wrapped(dl, rstr(loc, strs[1]), px + tx, y, pw - tx, 12.5, 18, th.text_secondary) + 4
		if bad, has := u.set_bad.?; has && bad == s {
			y += draw_text_wrapped(dl, fmt.tprintf(rstr(loc, .Set_Failed), string(u.set_err[:u.set_errn])), px + tx, y, pw - tx, 12.5, 18, sbg_failed_color(th)) + 4
		}
		if !u.facts.admin {
			y += 4
			continue
		}
		busy, any_busy := u.setting.?
		l := rstr(loc, strs[2])
		r := Rect{px + tx, y + 2, measure_text(l, 12.5, .Regular) + 28, 30}
		if any_busy && busy == s {
			draw_text_ellipsized(dl, rstr(loc, .Changing), r.x, Rect{r.x, r.y, pw - tx, r.h}, pw - tx, 12.5, th.text_secondary, .Regular)
		} else if any_busy {
			draw_rect(dl, r, Color{0, 0, 0, 0}, r.h * 0.5, th.border, 1.0)
			draw_text_center(dl, l, r, 12.0, th.text_muted, .Regular)
		} else {
			draw_ff_button(dl, r, l, .Outline, th, .Compact, live && rect_contains(r, mx, my), false, false)
			u.set_r[s] = r
		}
		y += 40
	}
	if u.restart {
		y += 6
		y += draw_text_wrapped(dl, rstr(loc, .Restart), px, y, pw, 12.5, 18, th.text) + 8
	}
	if wrong && !u.facts.admin {
		y += 6
		y += draw_text_wrapped(dl, rstr(loc, .Not_Admin), px, y, pw, 12.5, 18, th.text_secondary) + 6
		y = copy_box(dl, .Fix, cached_wake_line(u.facts), px, y, pw, th, loc, live, mx, my) + 6
		l := rstr(loc, .Look_Again)
		u.look_r = Rect{px, y, measure_text(l, 12.5, .Regular) + 28, 30}
		draw_ff_button(dl, u.look_r, l, .Outline, th, .Compact, live && rect_contains(u.look_r, mx, my), false, false)
		y += 38
	}
	return
}

remote_setup_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	u := &g_rsetup
	loc := app.locale
	host := remote_setup_host()
	fresh := u.host_len == 0 // no host yet
	hi := fresh ? -1 : remote_host_index(host)
	if hi < 0 && !fresh {
		remote_setup_close(app)
		return
	}
	u.field_r, u.find_r, u.save_r, u.copy_r, u.again_r, u.picks_r = {}, {}, {}, {}, {}, {}
	u.pick_r, u.login_r, u.pick_do_r = {}, {}, {}
	u.make_r, u.trust_r, u.set_r, u.look_r, u.guide_r, u.add_r = {}, {}, {}, {}, {}, {}
	if u.copied_t > 0 {
		u.copied_t = max(0, u.copied_t - dt)
		anim = true
	}
	cn := fresh ? nil : g_remote.conns[hi]
	st := cn != nil ? remote_conn_state(cn) : .Offline
	online := !fresh && st == .Online
	stats := online ? remote_conn_stats(cn) : Remote_Stats{}
	err, host_os := "", ""
	if cn != nil {
		err = remote_conn_err(cn)
		sync.mutex_lock(&cn.mu)
		host_os = strings.clone(cn.host_os, context.temp_allocator)
		sync.mutex_unlock(&cn.mu)
	}
	windows := len(host_os) == 0 || host_os == "windows" // until it says otherwise
	at, stuck := remote_setup_step(online, stats, err)
	if !online do u.facts_is, u.restart = .Not_Asked, false // it may come back changed
	else if host_os == "windows" do want(&u.facts_is, .Settings)

	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	foot := u.pick && online && remote_pick_wanted() != {}
	if foot do vp.h -= REMOTE_PICK_FOOT
	px := pane.x + 28
	pw := max(260.0, pane.w - 56)
	live := is_top && rect_contains(vp, mx, my)
	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)
	y := pane.y + 66 - scroll_shown(sa)

	heading :: proc(dl: ^Draw_List, s: string, px, y, pw: f32, th: ^Theme) -> f32 {
		draw_text_ellipsized(dl, s, px, Rect{px, y, pw, 20}, pw, 12.0, th.text_muted, .Medium)
		return y + 26
	}

	if u.pick {
		if online do want(&u.seen_is, .Agents)
		y = online || u.seen_is == .Yes ? remote_pick_draw(dl, app, px, y, pw, th, live, mx, my) : y + draw_text_wrapped(dl, remote_host_state_label(app, host, st), px, y, pw, 12.5, 18, th.text_secondary)
		dl.fade = old_fade
		dl.clip = old_clip
		anim |= remote_setup_scroll(dl, app, y, vp, th, mx, my, dt)
		if foot do remote_pick_foot(dl, loc, pane, px, th, is_top, mx, my)
		return
	}
	if fresh {
		y = draw_line(dl, px, y, pw, th, loc, live, mx, my)
		if u.key_is == .Yes {
			y += 14
			l := rtr(loc, .Connect_Host)
			u.add_r = Rect{px, y, measure_text(l, 12.5, .Regular) + 28, 30}
			draw_ff_button(dl, u.add_r, l, .Outline, th, .Compact, live && rect_contains(u.add_r, mx, my), false, false)
			y += 30
		}
		dl.fade = old_fade
		dl.clip = old_clip
		anim |= remote_setup_scroll(dl, app, y, vp, th, mx, my, dt)
		return
	}

	// What Diri sees
	if stuck && !online && st == .Offline && !remote_conn_waking(cn) {
		al := rstr(loc, .Again)
		aw := measure_text(al, 12.0, .Regular) + 20
		u.again_r = Rect{px + pw - aw + 10, y - 2, aw, 24}
		draw_ff_button(dl, u.again_r, al, .Ghost, th, .Compact, live && rect_contains(u.again_r, mx, my), false, false)
	}
	y = heading(dl, rstr(loc, .Connect), px, y, pw, th)
	TX :: f32(24)
	for step in Remote_Setup_Step.Answers ..= Remote_Setup_Step.Agents {
		title, how: Remote_Setup_Str
		switch step {
		case .Answers: title, how = .Answers, .Answers_How
		case .Trusted: title, how = .Trusted, .Trusted_How
		case .Key:     title, how = .Key, .Key_How
		case .Ready:   title, how = .Ready, .Ready
		case .Agents:  title, how = .Agents, .Agents
		case .Done:    continue
		}
		done := step < at
		if done {
			draw_check_icon(dl, px + 7, y + 11, th.text_secondary)
		} else {
			draw_rect(dl, Rect{px + 2, y + 6, 10, 10}, Color{0, 0, 0, 0}, 5.0, step == at ? th.text_secondary : th.border_strong, 1.0)
		}
		draw_text_ellipsized(dl, rstr(loc, title), px + TX, Rect{px + TX, y, pw - TX, 22}, pw - TX, 13.0, done || step == at ? th.text : th.text_muted, .Regular)
		y += 24
		if step == .Agents && online {
			if note, failed := remote_install_note(loc, remote_setup_host()); len(note) > 0 {
				y += draw_text_wrapped(dl, note, px + TX, y, pw - TX, 12.5, 18, failed ? sbg_failed_color(th) : th.text_secondary) + 4
			}
			l := rstr(loc, .Pick_Menu)
			u.picks_r = Rect{px + TX, y + 2, measure_text(l, 12.5, .Regular) + 28, 30}
			draw_ff_button(dl, u.picks_r, l, .Outline, th, .Compact, live && rect_contains(u.picks_r, mx, my), false, false)
			y += 40
			continue
		}
		if step != at || !stuck do continue
		if step == .Trusted {
			changed := strings.contains(err, "@@@@") || strings.contains(err, "IDENTIFICATION") // not a first meeting: ssh's own words matter
			if !changed do want(&u.hkey_is, .Host_Key)
			if u.hkey_is == .Asking {
				draw_text_ellipsized(dl, rstr(loc, .Looking), px + TX, Rect{px + TX, y, pw - TX, 22}, pw - TX, 12.5, th.text_muted, .Regular)
				y += 22
			} else if u.hkey_is == .Yes && !changed {
				y += draw_text_wrapped(dl, rstr(loc, .Trust_How), px + TX, y, pw - TX, 12.5, 18, th.text_secondary) + 2
				y += draw_text_wrapped(dl, cached_host_fingerprint(string(u.hkey_buf[:u.hkey_len])), px + TX, y, pw - TX, 12.0, 18, th.text, .Mono) + 6
				l := rstr(loc, .Trust)
				u.trust_r = Rect{px + TX, y, measure_text(l, 12.5, .Regular) + 28, 30}
				draw_ff_button(dl, u.trust_r, l, .Outline, th, .Compact, live && rect_contains(u.trust_r, mx, my), false, false)
				y += 32
			} else {
				y += draw_text_wrapped(dl, rstr(loc, u.hkey_bad ? .Trust_Failed : .Trusted_How), px + TX, y, pw - TX, 12.5, 18, th.text_secondary) + 6
				y = copy_box(dl, .Ssh, fmt.tprintf("ssh %s", privacy_mode_active() ? "…" : remote_setup_host()), px + TX, y, pw - TX, th, loc, live, mx, my)
			}
			y += 8
			continue
		}
		text := step == .Ready ? remote_first_line(err) : rstr(loc, how) // it says what is wrong itself
		y += draw_text_wrapped(dl, text, px + TX, y, pw - TX, 12.5, 18, th.text_secondary)
		// One that has connected before only has to be on.
		if windows && (step == .Key || step == .Answers && remote_host_last_seen(hi) == 0) {
			y = draw_line(dl, px + TX, y + 8, pw - TX, th, loc, live, mx, my)
		}
		y += 8
	}

	// How it is woken
	y = heading(dl, rstr(loc, .Wake), px, y + 16, pw, th)
	ime: [4]f32
	label :: proc(dl: ^Draw_List, s: string, x, y, w: f32, th: ^Theme) {
		draw_text_ellipsized(dl, s, x, Rect{x, y, w, 18}, w, 12.0, th.text_secondary, .Regular)
	}
	find := rstr(loc, u.finding ? .Mac_Finding : .Mac_Find)
	fw := measure_text(find, 12.5, .Regular) + 28
	label(dl, rstr(loc, .Mac), px, y, pw, th)
	y += 21
	u.field_r[.Mac] = Rect{px, y, min(220.0, pw - fw - 8), 32}
	draw_ff_text_input(dl, u.field_r[.Mac], &g_rsetup_fields[.Mac], "01-23-45-67-89-AB", u.focus == .Mac, th, &ime, 8.0)
	fr := Rect{u.field_r[.Mac].x + u.field_r[.Mac].w + 8, y + 1, fw, 30}
	if u.finding {
		draw_text_ellipsized(dl, find, fr.x + 4, fr, fr.w, 12.5, th.text_secondary, .Regular)
	} else {
		draw_ff_button(dl, fr, find, .Outline, th, .Compact, live && rect_contains(fr, mx, my), false, false)
		u.find_r = fr
	}
	y += 42
	PORT_W :: f32(84)
	aw := min(320.0, pw - PORT_W - 12)
	label(dl, rstr(loc, .Addr), px, y, aw, th)
	label(dl, rstr(loc, .Port), px + aw + 12, y, PORT_W, th)
	y += 21
	u.field_r[.Addr] = Rect{px, y, aw, 32}
	u.field_r[.Port] = Rect{px + aw + 12, y, PORT_W, 32}
	draw_ff_text_input(dl, u.field_r[.Addr], &g_rsetup_fields[.Addr], "home.example.com", u.focus == .Addr, th, &ime, 8.0)
	draw_ff_text_input(dl, u.field_r[.Port], &g_rsetup_fields[.Port], "9", u.focus == .Port, th, &ime, 8.0)
	y += 40
	if note, has := u.note.?; has {
		y += draw_text_wrapped(dl, rstr(loc, note), px, y, pw, 12.5, 18, note == .Mac_None ? th.text_secondary : sbg_failed_color(th)) + 8
	}
	if remote_setup_changed() {
		sl := rstr(loc, .Save)
		u.save_r = Rect{px, y, measure_text(sl, 13.0, .Regular) + 32, 30}
		draw_ff_button(dl, u.save_r, sl, .Primary, th, .Compact, live && rect_contains(u.save_r, mx, my), false, false)
		y += 38
	}

	known := online && u.facts_is == .Yes
	if online && u.facts_is == .Asking {
		y += 6
		draw_text_ellipsized(dl, rstr(loc, .Looking), px, Rect{px, y, pw, 22}, pw, 12.5, th.text_muted, .Regular)
		y += 26
	} else if known {
		y = draw_settings(dl, px, y + 10, pw, TX, th, loc, live, mx, my)
	}

	// What only someone there can check
	gl := rstr(loc, .Guide)
	gw := measure_text(gl, 12.0, .Regular) + 20
	u.guide_r = Rect{px + pw - gw + 10, y + 10, gw, 24}
	draw_ff_button(dl, u.guide_r, gl, .Ghost, th, .Compact, live && rect_contains(u.guide_r, mx, my), false, false)
	y = heading(dl, rstr(loc, .By_Hand), px, y + 12, pw, th)
	Item :: struct {
		name, how: Remote_Setup_Str,
		show:      bool,
	}
	adapter := !known || u.facts.settings[.Magic] == .Unknown || u.facts.settings[.Device] == .Unknown // someone has to look
	items := [?]Item{
		{.Bios, .Bios_How, true},
		{.Adapter, adapter ? .Adapter_How : .Adapter_Cable, windows && (adapter || !u.facts.cable)},
		{.Fast, .Fast_How, windows && !(known && u.facts.settings[.Fast] != .Unknown)},
		{.Sleep, .Sleep_How, !(known && u.facts.settings[.Sleep] != .Unknown)},
		{.Router, .Router_How, len(typed(.Addr)) > 0},
		{.Test, .Test_How, true},
	}
	lw: f32 = 0
	for it in items do if it.show do lw = max(lw, measure_text(rstr(loc, it.name), 12.5, .Regular))
	for it in items {
		if !it.show do continue
		how := rstr(loc, it.how)
		if it.name == .Router {
			port, pok := strconv.parse_int(typed(.Port), 10)
			how = fmt.tprintf(how, pok && port > 0 ? port : WAKE_PORT)
		}
		draw_text_ellipsized(dl, rstr(loc, it.name), px, Rect{px, y, lw + 4, 18}, lw + 4, 12.5, th.text_muted, .Regular)
		vx := px + lw + 18
		y += draw_text_wrapped(dl, how, vx, y, px + pw - vx, 12.5, 18, th.text_secondary) + 7
	}

	dl.fade = old_fade
	dl.clip = old_clip
	anim |= remote_setup_scroll(dl, app, y, vp, th, mx, my, dt)
	return
}

@(private = "file")
remote_setup_scroll :: proc(dl: ^Draw_List, app: ^App_State, y: f32, vp: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	sa := &app.settings_scroll
	sa.content_h = y + 16 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)
	return
}

// The back arrow is the title's (settings_simple.odin). The page takes every click.
remote_setup_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_rsetup
	if g_set_gen.back_r.w > 0 && rect_contains(g_set_gen.back_r, x, y) {
		remote_setup_close(app)
		return true
	}
	if u.pick do return remote_pick_click(app, x, y)
	u.focus = nil
	for r, f in u.field_r do if rect_contains(r, x, y) {
		u.focus = f
		return true
	}
	for r, s in u.set_r do if r.w > 0 && rect_contains(r, x, y) {
		u.setting = s
		u.set_bad = nil
		remote_setup_ask(.Settings, remote_setup_host(), set = s)
		return true
	}
	for r, which in u.copy_r do if r.w > 0 && rect_contains(r, x, y) {
		text: string
		switch which {
		case .Ssh:  text = fmt.tprintf("ssh %s", remote_setup_host())
		case .Line: text = remote_windows_open_line(string(u.key_buf[:u.key_len]))
		case .Fix:  text = remote_windows_wake_line(u.facts)
		}
		diri_os_clipboard_set(raw_data(text), i32(len(text)))
		u.copied, u.copied_t = which, 1.5
		return true
	}
	switch {
	case rect_contains(u.picks_r, x, y):
		remote_pick_open(app, remote_host_index(remote_setup_host()), false)
	case rect_contains(u.find_r, x, y):
		u.finding = true
		u.note = nil
		j := new(Find_Job, runtime.heap_allocator())
		j.host = strings.clone(remote_setup_host(), runtime.heap_allocator())
		if cn := remote_host_conn(j.host); cn != nil {
			j.online = remote_conn_state(cn) == .Online
			sync.mutex_lock(&cn.mu)
			j.host_os = strings.clone(cn.host_os, runtime.heap_allocator())
			sync.mutex_unlock(&cn.mu)
		}
		diri_os_dispatch_async_bg(find_work, find_done, j)
	case rect_contains(u.save_r, x, y):
		_ = remote_setup_save()
	case rect_contains(u.again_r, x, y):
		if cn := remote_host_conn(remote_setup_host()); cn != nil do remote_conn_kick(cn)
	case rect_contains(u.make_r, x, y):
		u.key_is = .Asking
		remote_setup_ask(.Make_Key, remote_setup_host())
	case rect_contains(u.trust_r, x, y):
		u.hkey_is = .Asking
		remote_setup_ask(.Trust, remote_setup_host(), string(u.hkey_buf[:u.hkey_len]))
	case rect_contains(u.look_r, x, y):
		u.facts_is = .Not_Asked
	case rect_contains(u.guide_r, x, y):
		diri_os_open_url("https://diri.sh/docs/remote-hosts/#wake-a-computer-that-is-off")
	case rect_contains(u.add_r, x, y):
		remote_setup_close(app)
		remote_palette_enter(app)
	case:
		return false
	}
	return true
}

remote_setup_key :: proc(app: ^App_State, e: Event) -> bool {
	u := &g_rsetup
	if !u.open do return false
	if e.key == .Escape {
		if u.focus != nil do u.focus = nil
		else do remote_setup_close(app)
		return true
	}
	f, typing := u.focus.?
	if !typing do return false
	fld := &g_rsetup_fields[f]
	has_cmd := (e.mods & MOD_CMD) != 0
	#partial switch e.key {
	case .Enter:
		_ = remote_setup_save()
		return true
	case .Tab:
		n := len(Remote_Setup_Field)
		u.focus = Remote_Setup_Field((int(f) + ((e.mods & MOD_SHIFT) != 0 ? n - 1 : 1)) % n)
		return true
	case .V:
		if has_cmd {
			buf: [512]u8
			if n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf))); n > 0 do field_append_text(fld, strings.trim_space(string(buf[:n])))
			u.note = nil
			return true
		}
	case .C, .X:
		if has_cmd {
			if sel := field_selected_text(fld); len(sel) > 0 {
				diri_os_clipboard_set(raw_data(sel), i32(len(sel)))
				if e.key == .X do field_delete_selection(fld)
			}
			return true
		}
	}
	field_handle_event(fld, e)
	u.note = nil
	return true
}

remote_setup_text :: proc(app: ^App_State, e: Event) -> bool {
	f, typing := g_rsetup.focus.?
	if !g_rsetup.open || !typing do return false
	field_handle_event(&g_rsetup_fields[f], e)
	g_rsetup.note = nil
	return true
}
