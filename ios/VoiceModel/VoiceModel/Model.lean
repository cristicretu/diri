/-
Hands-free voice mode for the iPhone app, as a state machine.

`step` takes the current state and one event and returns the next state and
the effects the phone must carry out, in order. The Swift reducer
(`ios/DiriPhone/Voice/VoiceMode.swift`) is a line-by-line copy of this file:
same states, same events, same effects, same order.

Hardware is never stored. What the microphone, the recogniser and the speaker
are doing follows from the phase (`audioOf`), and the only way the phone moves
them is by running one of four fixed effect sequences (`entry`). The proofs in
`Proofs.lean` check that those sequences never overlap the microphone and the
speaker, even halfway through.
-/
namespace Voice

abbrev Chat := Nat
abbrev Text := String

/-- What the next words answer. -/
inductive Purpose where
  | message
  | approval (id : String)
  | ask (id : String) (options : List Text)
  deriving DecidableEq, Repr

/-- An approval or a question the agent is waiting on, and how to read it aloud. -/
structure Prompt where
  purpose : Purpose
  text : Text
  deriving DecidableEq, Repr

inductive Phase where
  /-- Voice mode is off. Nothing is held. -/
  | off
  /-- The recogniser hears the person, for this purpose. -/
  | listening (purpose : Purpose)
  /-- A message was handed over; waiting for the Mac to confirm it. -/
  | sending
  /-- The agent is working. The phone is quiet. -/
  | waiting
  /-- Reading something aloud. -/
  | speaking
  /-- A call, Siri, a lost audio route or a failing recogniser stopped the audio. -/
  | paused
  deriving DecidableEq, Repr

structure State where
  phase : Phase := .off
  /-- The chat voice mode was started in. -/
  chat : Chat := 0
  /-- The words heard so far in this utterance. -/
  heard : Text := ""
  /-- The id of the message handed over and not yet confirmed. -/
  pending : Option Nat := none
  /-- A reply, or a notice, waiting to be read. -/
  unread : Option Text := none
  /-- The approval or question the agent is waiting on. -/
  prompt : Option Prompt := none
  /-- Whether `prompt` has been read aloud. -/
  promptRead : Bool := false
  working : Bool := false
  online : Bool := true
  /-- The last finished turn read (or skipped), so a turn is never read twice. -/
  lastTurn : String := ""
  /-- Moves on every listen and every read, so a late callback finds it is late. -/
  epoch : Nat := 0
  /-- Recogniser failures in a row with nothing heard. -/
  fails : Nat := 0
  /-- The next message id. Never goes back, so no id is sent twice. -/
  nextId : Nat := 0
  deriving Repr

inductive Event where
  /-- The person turns voice mode on in `chat`, as the chat stands now. -/
  | turnOn (chat : Chat) (working : Bool) (prompt : Option Prompt) (lastTurn : String)
  | turnOff
  /-- The one control: send now, stop reading and listen, or resume. -/
  | tap
  /-- The recogniser's whole utterance so far. -/
  | heard (epoch : Nat) (text : Text)
  /-- The person stopped talking long enough. -/
  | silence (epoch : Nat)
  | hearingFailed (epoch : Nat)
  /-- Reading aloud finished by itself. -/
  | spoken (epoch : Nat)
  | delivered (id : Nat)
  | notDelivered (id : Nat)
  | turnStarted (chat : Chat)
  | turnFinished (chat : Chat) (turn : String) (reply : Text)
  | asked (chat : Chat) (prompt : Prompt)
  | askClosed (chat : Chat)
  | networkLost
  | networkBack
  /-- A call, Siri, or the headphones went away. -/
  | interrupted
  | interruptionEnded
  | background
  | foreground
  | switchedChat (chat : Chat)
  deriving Repr

inductive Decision where
  | allow
  | deny
  deriving DecidableEq, Repr

inductive Effect where
  | sessionOn
  | sessionOff
  | micOn
  | micOff
  /-- Feed the microphone to a fresh recogniser for the current epoch. -/
  | listenOn
  | listenOff
  /-- Read aloud, for the current epoch. -/
  | say (text : Text)
  | hush
  | send (chat : Chat) (id : Nat) (words : Text)
  | decide (chat : Chat) (approval : String) (decision : Decision) (words : Text)
  /-- `choice` is the option the words named, if any; otherwise the words are the answer. -/
  | answer (chat : Chat) (ask : String) (choice : Option Text) (words : Text)
  /-- Keep the words in the chat's message field. -/
  | draft (chat : Chat) (words : Text)
  deriving DecidableEq, Repr

/-! ## Hardware -/

structure Audio where
  session : Bool
  mic : Bool
  listen : Bool
  speaker : Bool
  deriving DecidableEq, Repr

/-- The microphone and the speaker are never on together, and the recogniser
only runs on an open microphone. -/
def Audio.safe (a : Audio) : Bool := !(a.mic && a.speaker) && (!a.listen || a.mic)

def apply (a : Audio) : Effect → Audio
  | .sessionOn => { a with session := true }
  | .sessionOff => { a with session := false }
  | .micOn => { a with mic := true }
  | .micOff => { a with mic := false }
  | .listenOn => { a with listen := true }
  | .listenOff => { a with listen := false }
  | .say _ => { a with speaker := true }
  | .hush => { a with speaker := false }
  | _ => a

/-- The hardware after running the effects in order. -/
def run (a : Audio) : List Effect → Audio
  | [] => a
  | f :: fs => run (apply a f) fs

/-- Every moment while running the effects, the first one included, is safe. -/
def allSafe (a : Audio) : List Effect → Bool
  | [] => a.safe
  | f :: fs => a.safe && allSafe (apply a f) fs

/-- What each phase holds. Waiting and sending keep the microphone open without
a recogniser: iOS keeps a recording app alive with the screen locked, and no
sound is captured into words. -/
def audioOf : Phase → Audio
  | .off | .paused => ⟨false, false, false, false⟩
  | .listening _ => ⟨true, true, true, false⟩
  | .sending | .waiting => ⟨true, true, false, false⟩
  | .speaking => ⟨true, false, false, true⟩

/-- The four ways into a phase. The speaker stops before the microphone opens,
and the microphone closes before the speaker starts. -/
def quietFx : List Effect := [.hush, .listenOff, .micOff, .sessionOff]
def hearFx : List Effect := [.hush, .sessionOn, .micOn, .listenOn]
def standbyFx : List Effect := [.hush, .listenOff, .sessionOn, .micOn]
def talkFx (t : Text) : List Effect := [.listenOff, .micOff, .sessionOn, .say t]

/-! ## Words -/

/-- Lower-case ASCII letters and digits; everything else separates words. -/
def norm (c : Char) : Char := if c.isAlphanum then c.toLower else ' '

def words (t : Text) : List String :=
  ((String.ofList (t.toList.map norm)).splitOn " ").filter (· ≠ "")

/-- Any of these words, anywhere, means no. -/
def denyWords : List String :=
  ["no", "not", "nope", "deny", "don", "dont", "stop", "cancel", "reject", "never", "wait", "hold"]

/-- Only these whole answers mean yes. -/
def allowPhrases : List (List String) :=
  [["allow"], ["allow", "it"], ["allow", "once"], ["yes"], ["yes", "allow"], ["yes", "allow", "it"],
   ["yes", "please"], ["approve"], ["approved"], ["go", "ahead"]]

inductive Verdict where
  | allow
  | deny
  | unclear
  deriving DecidableEq, Repr

def verdict (t : Text) : Verdict :=
  let ws := words t
  if ws.any (fun w => denyWords.contains w) then .deny
  else if allowPhrases.contains ws then .allow
  else .unclear

/-- The option whose words the person said, if any. -/
def choose (t : Text) (options : List Text) : Option Text :=
  options.find? (fun o => words o == words t)

def againText : Text := "Say allow or deny."
def missedText : Text := "I missed the end. Your words are in the message field."
def notSentText : Text := "That message didn't reach your Mac. It's in the chat to send again."

/-! ## Moves -/

/-- What an answer would be for, right now. -/
def target (s : State) : Purpose :=
  match s.prompt with
  | some p => p.purpose
  | none => .message

def speak (s : State) (t : Text) : State × List Effect :=
  ({ s with phase := .speaking, heard := "", epoch := s.epoch + 1 }, talkFx t)

def listen (s : State) (p : Purpose) : State × List Effect :=
  ({ s with phase := .listening p, heard := "", epoch := s.epoch + 1, fails := 0 }, hearFx)

def standby (s : State) (p : Phase) : State × List Effect :=
  ({ s with phase := p, heard := "" }, standbyFx)

/-- The words heard so far, kept in the message field. -/
def keepHeard (s : State) : List Effect :=
  if s.heard = "" then [] else [.draft s.chat s.heard]

/-- What comes next once nothing is in progress: an unread question first,
then an unread reply, then waiting on the Mac or the agent, then listening. -/
def settle (s : State) : State × List Effect :=
  match s.prompt, s.promptRead with
  | some p, false => speak { s with promptRead := true } p.text
  | _, _ =>
    match s.unread with
    | some r => speak { s with unread := none } r
    | none =>
      if s.pending.isSome then standby s .sending
      else if s.working then standby s .waiting
      else listen s (target s)

/-- Prepends effects that do not touch the hardware. -/
def prefixFx (fx : List Effect) (r : State × List Effect) : State × List Effect := (r.1, fx ++ r.2)

def turnOffState (s : State) : State × List Effect :=
  ({ chat := s.chat, nextId := s.nextId, epoch := s.epoch + 1 }, keepHeard s ++ quietFx)

/-- Stops all audio. A question being answered is read again on resuming:
after a call, nobody remembers it. -/
def pause (s : State) : State × List Effect :=
  ({ s with phase := .paused, heard := "", promptRead := false, epoch := s.epoch + 1 }, keepHeard s ++ quietFx)

/-- Words meant for something that is no longer there, or said before an
approval or question was read, are kept, not used. -/
def stale (s : State) (p : Purpose) : Bool :=
  (s.prompt.isSome && !s.promptRead) || (p != .message && s.prompt.map (·.purpose) != some p)

/-- An answer to approval `id`: only a clear yes allows. -/
def judge (s : State) (id : String) (w : Text) : State × List Effect :=
  match verdict w with
  | .allow => prefixFx [.decide s.chat id .allow w] (settle { s with prompt := none, promptRead := false, working := true })
  | .deny => prefixFx [.decide s.chat id .deny w] (settle { s with prompt := none, promptRead := false, working := true })
  | .unclear => prefixFx [.draft s.chat w] (speak s againText)

/-- Uses words `w` for purpose `p`. -/
def use (s : State) (w : Text) : Purpose → State × List Effect
  | .message => prefixFx [.send s.chat s.nextId w] (settle { s with pending := some s.nextId, nextId := s.nextId + 1 })
  | .approval id => judge s id w
  | .ask id options =>
    prefixFx [.answer s.chat id (choose w options) w] (settle { s with prompt := none, promptRead := false, working := true })

/-- The person finished an utterance while listening for `p`. -/
def finish (s : State) (p : Purpose) : State × List Effect :=
  if stale s p then prefixFx [.draft s.chat s.heard] (settle { s with heard := "" })
  else use { s with heard := "" } s.heard p

def isListening : Phase → Bool
  | .listening _ => true
  | _ => false

/-- Quiet now, or listening with nothing said yet: something new can be read at once. -/
def free (s : State) : Bool :=
  s.phase == .waiting || (isListening s.phase && s.heard == "")

def onTap (s : State) : State × List Effect :=
  match s.phase with
  | .listening p => if s.heard != "" then finish s p else (s, [])
  | .speaking | .waiting => listen s (target s)
  | .paused => settle s
  | _ => (s, [])

def onHearingFailed (s : State) : State × List Effect :=
  if s.heard != "" then prefixFx [.draft s.chat s.heard] (speak { s with heard := "" } missedText)
  else if s.fails < 2 then ({ s with epoch := s.epoch + 1, fails := s.fails + 1 }, hearFx)
  else pause s

def onDelivered (s : State) : State × List Effect :=
  if s.phase == .sending then settle { s with pending := none, working := true }
  else ({ s with pending := none, working := true }, [])

def onNotDelivered (s : State) : State × List Effect :=
  if s.phase == .sending then settle { s with pending := none, unread := some notSentText }
  else ({ s with pending := none, unread := some notSentText }, [])

def onTurnStarted (s : State) : State × List Effect :=
  if isListening s.phase && s.heard == "" then standby { s with working := true } .waiting
  else ({ s with working := true }, [])

def onTurnFinished (s : State) (turn : String) (reply : Text) : State × List Effect :=
  let next := { s with working := false, lastTurn := turn, unread := if reply == "" then s.unread else some reply }
  if free s then settle next else (next, [])

def onAsked (s : State) (prompt : Prompt) : State × List Effect :=
  let next := { s with prompt := some prompt, promptRead := false, working := false }
  if free s then settle next else (next, [])

def onAskClosed (s : State) : State × List Effect :=
  match s.phase with
  | .listening .message => ({ s with prompt := none, promptRead := false }, [])
  | .listening _ => prefixFx (keepHeard s) (settle { s with prompt := none, promptRead := false, heard := "" })
  | _ => ({ s with prompt := none, promptRead := false }, [])

def step (s : State) (e : Event) : State × List Effect :=
  match s.phase, e with
  | .off, .turnOn c working prompt last =>
    settle { chat := c, working, prompt, lastTurn := last, epoch := s.epoch + 1, nextId := s.nextId }
  | .off, _ => (s, [])
  | _, .turnOn .. => (s, [])
  | _, .turnOff => turnOffState s
  | _, .switchedChat c => if c = s.chat then (s, []) else turnOffState s
  | .listening _, .heard ep t => if ep = s.epoch then ({ s with heard := t, fails := 0 }, []) else (s, [])
  | _, .heard .. => (s, [])
  | .listening p, .silence ep => if ep = s.epoch && s.heard != "" then finish s p else (s, [])
  | _, .silence _ => (s, [])
  | _, .tap => onTap s
  | .listening _, .hearingFailed ep => if ep = s.epoch then onHearingFailed s else (s, [])
  | _, .hearingFailed _ => (s, [])
  | .speaking, .spoken ep => if ep = s.epoch then settle s else (s, [])
  | _, .spoken _ => (s, [])
  | _, .delivered id => if s.pending = some id then onDelivered s else (s, [])
  | _, .notDelivered id => if s.pending = some id then onNotDelivered s else (s, [])
  | _, .turnStarted c => if c = s.chat then onTurnStarted s else (s, [])
  | _, .turnFinished c turn reply =>
    if c = s.chat && turn != s.lastTurn then onTurnFinished s turn reply else (s, [])
  | _, .asked c prompt => if c = s.chat && s.prompt != some prompt then onAsked s prompt else (s, [])
  | _, .askClosed c => if c = s.chat && s.prompt.isSome then onAskClosed s else (s, [])
  | _, .networkLost => ({ s with online := false }, [])
  | _, .networkBack => ({ s with online := true }, [])
  | _, .interrupted => pause s
  | .paused, .interruptionEnded => settle s
  | _, .interruptionEnded => (s, [])
  | .paused, .foreground => settle s
  | _, .foreground => (s, [])
  | _, .background => (s, [])

/-- Runs events from a state, collecting every effect. -/
def runAll (s : State) : List Event → State × List Effect
  | [] => (s, [])
  | e :: es =>
    let r := step s e
    let rest := runAll r.1 es
    (rest.1, r.2 ++ rest.2)

end Voice
