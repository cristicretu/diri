import VoiceModel.Model

/-!
Fixed event scripts and the exact effects they produce. `VoiceModeTests`
(`ios/DiriPhoneTests/VoiceModeTests.swift`) replays the same scripts through the
Swift reducer and expects the same lines, so the two implementations cannot
drift apart unnoticed.
-/
namespace Voice

def Decision.code : Decision → String
  | .allow => "allow"
  | .deny => "deny"

def Effect.code : Effect → String
  | .sessionOn => "sessionOn"
  | .sessionOff => "sessionOff"
  | .micOn => "micOn"
  | .micOff => "micOff"
  | .listenOn => "listenOn"
  | .listenOff => "listenOff"
  | .say t => s!"say {t}"
  | .hush => "hush"
  | .send c id w => s!"send {c} {id} {w}"
  | .decide c id d w => s!"decide {c} {id} {d.code} {w}"
  | .answer c id choice w => s!"answer {c} {id} {choice.getD "-"} {w}"
  | .draft c w => s!"draft {c} {w}"

def Phase.code : Phase → String
  | .off => "off"
  | .listening .message => "listening message"
  | .listening (.approval id) => s!"listening approval {id}"
  | .listening (.ask id _) => s!"listening ask {id}"
  | .sending => "sending"
  | .waiting => "waiting"
  | .speaking => "speaking"
  | .paused => "paused"

/-- Every effect, then the final phase. -/
def replay (es : List Event) : List String :=
  let r := runAll {} es
  r.2.map Effect.code ++ [r.1.phase.code]

def approvalPrompt : Prompt := ⟨.approval "ap_1", "Opus asks to run pnpm db:migrate. Say allow or deny."⟩
def askPrompt : Prompt := ⟨.ask "ask_1" ["All of them", "Only bright ones", "None"], "Which photos should dim?"⟩

/-- Talk, wait, hear the reply, then turn off while it is read again. -/
def conversation : List Event :=
  [.turnOn 7 false none "t0", .heard 2 "mail the customers", .silence 2, .delivered 0, .turnStarted 7,
   .turnFinished 9 "x" "Not this chat.", .turnFinished 7 "t1" "Done. Tests pass.", .spoken 3,
   .heard 4 "and the refunds", .silence 4, .delivered 1, .turnFinished 7 "t2" "Refunds too.", .turnOff]

/-- An approval: something unclear asks again, then a clear yes. -/
def approval : List Event :=
  [.turnOn 7 false (some approvalPrompt) "t0", .spoken 2, .heard 3 "what is that", .silence 3, .spoken 4,
   .heard 5 "yes allow it", .silence 5, .turnFinished 7 "t1" "Migrated.", .tap, .heard 7 "no thanks", .turnOff]

/-- A question answered by an option's words; a call in the middle of an answer. -/
def question : List Event :=
  [.turnOn 7 false (some askPrompt) "t0", .spoken 2, .heard 3 "only", .interrupted, .interruptionEnded,
   .spoken 5, .heard 6 "Only bright ones.", .tap, .networkLost, .turnFinished 7 "t1" "", .heard 7 "x",
   .hearingFailed 7, .switchedChat 9]

#guard replay conversation ==
  ["hush", "sessionOn", "micOn", "listenOn", "send 7 0 mail the customers", "hush", "listenOff", "sessionOn",
   "micOn", "hush", "listenOff", "sessionOn", "micOn", "listenOff", "micOff", "sessionOn", "say Done. Tests pass.",
   "hush", "sessionOn", "micOn", "listenOn", "send 7 1 and the refunds", "hush", "listenOff", "sessionOn", "micOn",
   "hush", "listenOff", "sessionOn", "micOn", "listenOff", "micOff", "sessionOn", "say Refunds too.", "hush",
   "listenOff", "micOff", "sessionOff", "off"]

#guard replay approval ==
  ["listenOff", "micOff", "sessionOn", "say Opus asks to run pnpm db:migrate. Say allow or deny.", "hush",
   "sessionOn", "micOn", "listenOn", "draft 7 what is that", "listenOff", "micOff", "sessionOn",
   "say Say allow or deny.", "hush", "sessionOn", "micOn", "listenOn", "decide 7 ap_1 allow yes allow it", "hush",
   "listenOff", "sessionOn", "micOn", "listenOff", "micOff", "sessionOn", "say Migrated.", "hush", "sessionOn",
   "micOn", "listenOn", "draft 7 no thanks", "hush", "listenOff", "micOff", "sessionOff", "off"]

#guard replay question ==
  ["listenOff", "micOff", "sessionOn", "say Which photos should dim?", "hush", "sessionOn", "micOn", "listenOn",
   "draft 7 only", "hush", "listenOff", "micOff", "sessionOff", "listenOff", "micOff", "sessionOn",
   "say Which photos should dim?", "hush", "sessionOn", "micOn", "listenOn",
   "answer 7 ask_1 Only bright ones Only bright ones.", "hush", "listenOff", "sessionOn", "micOn", "hush", "sessionOn",
   "micOn", "listenOn", "draft 7 x", "listenOff", "micOff", "sessionOn",
   "say I missed the end. Your words are in the message field.", "hush", "listenOff", "micOff", "sessionOff", "off"]

end Voice
