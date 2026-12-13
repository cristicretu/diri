import VoiceModel.Model

/-!
What is proved here, in plain words (each theorem says it again above itself):

1. `never_speaks_and_listens`, `trace_never_speaks_and_listens`: the microphone
   and the speaker are never on at the same moment, so voice mode never hears
   itself.
2. `no_lost_words`: every finished utterance leaves exactly once, carrying
   exactly its words: sent, used as an answer, or kept as a draft.
   `sent_once`, `sent_once_nodup`: no message id is ever sent twice.
3. `nothing_sends_by_itself`: a message, decision or answer only follows the
   person finishing an utterance with words in it.
4. `turn_off_releases`, `recovers_after_interruption`,
   `paused_only_by_interruption`: off always releases everything; a pause
   always ends in a working state.
5. `other_chats_ignored`, `chat_fixed`, `effects_for_open_chat`: only the chat
   voice mode started in is read from or written to.
6. `approvals_need_clear_yes`, `verdict_allow`: only a clear yes allows.

Most proofs unfold one step of the machine and check every case; `simp` does
the bookkeeping. The step-by-step lemmas about `settle`, `finish` and the entry
sequences come first because every case uses them.
-/

set_option linter.unusedSimpArgs false

namespace Voice

/-! ## How effects are put together -/

/-- Effects that touch the network or the message field, never the hardware. -/
def isData : Effect → Bool
  | .send .. | .decide .. | .answer .. | .draft .. => true
  | _ => false

/-- The fixed sequence that enters a phase. -/
def entryOf : Phase → Text → List Effect
  | .off, _ | .paused, _ => quietFx
  | .listening _, _ => hearFx
  | .sending, _ | .waiting, _ => standbyFx
  | .speaking, t => talkFx t

/-- A step's effects: some data effects, then the entry into the new phase. -/
def Shaped (p : Phase) (fx : List Effect) : Prop :=
  ∃ data t, (∀ f ∈ data, isData f = true) ∧ fx = data ++ entryOf p t

theorem shaped_prefix {p fx} (data : List Effect) (hd : ∀ f ∈ data, isData f = true) (h : Shaped p fx) :
    Shaped p (data ++ fx) := by
  obtain ⟨d, t, hd', rfl⟩ := h
  refine ⟨data ++ d, t, ?_, by simp⟩
  intro f hf
  rcases List.mem_append.mp hf with h | h
  · exact hd f h
  · exact hd' f h

theorem speak_shaped (s : State) (t : Text) : (speak s t).1.phase = .speaking ∧ Shaped .speaking (speak s t).2 :=
  ⟨rfl, [], t, by simp, rfl⟩

theorem listen_shaped (s : State) (p : Purpose) :
    (listen s p).1.phase = .listening p ∧ Shaped (.listening p) (listen s p).2 :=
  ⟨rfl, [], "", by simp, rfl⟩

theorem standby_shaped (s : State) (p : Phase) (hp : p = .sending ∨ p = .waiting) :
    (standby s p).1.phase = p ∧ Shaped p (standby s p).2 := by
  refine ⟨rfl, [], "", by simp, ?_⟩
  rcases hp with rfl | rfl <;> rfl

/-- After settling, voice mode is reading, listening or waiting: never off or paused. -/
def Settled : Phase → Prop
  | .speaking | .listening _ | .sending | .waiting => True
  | _ => False

theorem settle_shaped (s : State) :
    Settled (settle s).1.phase ∧ Shaped (settle s).1.phase (settle s).2 := by
  unfold settle
  split
  · exact ⟨by simp [speak, Settled], (speak_shaped _ _).2⟩
  · split
    · exact ⟨by simp [speak, Settled], (speak_shaped _ _).2⟩
    · split
      · have := standby_shaped s .sending (.inl rfl); rw [this.1]; exact ⟨trivial, this.2⟩
      · split
        · have := standby_shaped s .waiting (.inr rfl); rw [this.1]; exact ⟨trivial, this.2⟩
        · have := listen_shaped s (target s); rw [this.1]; exact ⟨trivial, this.2⟩

theorem settle_heard (s : State) : (settle s).1.heard = "" := by
  unfold settle; split
  · rfl
  · split
    · rfl
    · split
      · rfl
      · split <;> rfl

theorem settle_chat (s : State) : (settle s).1.chat = s.chat := by
  unfold settle; split
  · rfl
  · split
    · rfl
    · split
      · rfl
      · split <;> rfl

theorem settle_nextId (s : State) : (settle s).1.nextId = s.nextId := by
  unfold settle; split
  · rfl
  · split
    · rfl
    · split
      · rfl
      · split <;> rfl

/-- `settle` and the entry helpers never emit data effects. -/
theorem settle_no_data (s : State) : ∀ f ∈ (settle s).2, isData f = false := by
  unfold settle; split
  · simp [speak, talkFx, isData]
  · split
    · simp [speak, talkFx, isData]
    · split
      · simp [standby, standbyFx, isData]
      · split
        · simp [standby, standbyFx, isData]
        · simp [listen, hearFx, isData]


theorem prefixFx_fst (fx : List Effect) (r : State × List Effect) : (prefixFx fx r).1 = r.1 := rfl
theorem prefixFx_snd (fx : List Effect) (r : State × List Effect) : (prefixFx fx r).2 = fx ++ r.2 := rfl

/-- Finishing an utterance is one data effect, then settling or asking again. -/
theorem finish_form (s : State) (p : Purpose) :
    ∃ d x, isData d = true ∧ (finish s p = prefixFx [d] (settle x) ∨ finish s p = prefixFx [d] (speak x againText)) := by
  unfold finish
  split
  · exact ⟨_, _, rfl, .inl rfl⟩
  · cases p with
    | message => exact ⟨_, _, rfl, .inl rfl⟩
    | ask => exact ⟨_, _, rfl, .inl rfl⟩
    | approval id =>
      simp only [use, judge]
      split
      · exact ⟨_, _, rfl, .inl rfl⟩
      · exact ⟨_, _, rfl, .inl rfl⟩
      · exact ⟨_, _, rfl, .inr rfl⟩

theorem finish_shaped (s : State) (p : Purpose) :
    Settled (finish s p).1.phase ∧ Shaped (finish s p).1.phase (finish s p).2 := by
  obtain ⟨d, x, hd, h | h⟩ := finish_form s p <;> rw [h, prefixFx_fst, prefixFx_snd]
  · exact ⟨(settle_shaped _).1, shaped_prefix _ (by simp [hd]) (settle_shaped _).2⟩
  · exact ⟨by simp [speak, Settled], shaped_prefix _ (by simp [hd]) (speak_shaped _ _).2⟩

theorem keepHeard_data (s : State) : ∀ f ∈ keepHeard s, isData f = true := by
  unfold keepHeard; split <;> simp [isData]

theorem pause_shaped (s : State) : (pause s).1.phase = .paused ∧ Shaped .paused (pause s).2 :=
  ⟨rfl, keepHeard s, "", keepHeard_data s, rfl⟩

theorem turnOff_shaped (s : State) : (turnOffState s).1.phase = .off ∧ Shaped .off (turnOffState s).2 :=
  ⟨rfl, keepHeard s, "", keepHeard_data s, rfl⟩

/-- A step either leaves the phase and the hardware alone, or emits data
effects followed by the one entry sequence of its new phase. -/
def Good (s : State) (r : State × List Effect) : Prop :=
  (r.2 = [] ∧ r.1.phase = s.phase) ∨ Shaped r.1.phase r.2

theorem good_same {s : State} {r : State × List Effect} (h1 : r.2 = []) (h2 : r.1.phase = s.phase) : Good s r :=
  .inl ⟨h1, h2⟩
theorem good_settle (s x : State) : Good s (settle x) := .inr (settle_shaped x).2
theorem good_finish (s x : State) (p : Purpose) : Good s (finish x p) := .inr (finish_shaped x p).2
theorem good_pause (s x : State) : Good s (pause x) := .inr (pause_shaped x).2
theorem good_off (s x : State) : Good s (turnOffState x) := .inr (turnOff_shaped x).2
theorem good_listen (s x : State) (p : Purpose) : Good s (listen x p) := .inr (listen_shaped x p).2
theorem good_prefix_speak (s x : State) (d : List Effect) (hd : ∀ f ∈ d, isData f = true) (t : Text) :
    Good s (prefixFx d (speak x t)) := .inr (shaped_prefix d hd (speak_shaped x t).2)
theorem good_prefix_settle (s x : State) (d : List Effect) (hd : ∀ f ∈ d, isData f = true) :
    Good s (prefixFx d (settle x)) := .inr (shaped_prefix d hd (settle_shaped x).2)

theorem good_tap (s : State) : Good s (onTap s) := by
  unfold onTap
  split
  · split
    · exact good_finish _ _ _
    · exact good_same rfl rfl
  · exact good_listen _ _ _
  · exact good_listen _ _ _
  · exact good_settle _ _
  · exact good_same rfl rfl

theorem good_hearingFailed (s : State) (h : isListening s.phase = true) : Good s (onHearingFailed s) := by
  unfold onHearingFailed
  split
  · exact good_prefix_speak _ _ _ (by simp [isData]) _
  · split
    · right
      refine ⟨[], "", by simp, ?_⟩
      cases hp : s.phase <;> simp_all [isListening, entryOf]
    · exact good_pause _ _

theorem good_turnStarted (s : State) : Good s (onTurnStarted s) := by
  unfold onTurnStarted
  split
  · exact .inr (standby_shaped _ _ (.inr rfl)).2
  · exact good_same rfl rfl

theorem good_ite_settle (s x : State) (c : Bool) (y : State) (hy : y.phase = s.phase) :
    Good s (if c then settle x else (y, [])) := by
  split
  · exact good_settle _ _
  · exact good_same rfl hy

theorem good_askClosed (s : State) : Good s (onAskClosed s) := by
  unfold onAskClosed
  split
  · exact good_same rfl rfl
  · exact good_prefix_settle _ _ _ (keepHeard_data _)
  · exact good_same rfl rfl

theorem step_good (s : State) (e : Event) : Good s (step s e) := by
  unfold step
  split <;> (repeat' split) <;>
    first
    | exact good_same rfl rfl
    | exact good_settle _ _
    | exact good_finish _ _ _
    | exact good_off _ _
    | exact good_pause _ _
    | exact good_tap _
    | exact good_turnStarted _
    | exact good_askClosed _
    | exact good_ite_settle _ _ _ _ rfl
    | (apply good_hearingFailed; simp_all [isListening])
    | skip


/-! ## 1. Never speaks and listens at once -/

theorem allSafe_unsafe (a : Audio) (h : a.safe = false) (ys : List Effect) : allSafe a ys = false := by
  cases ys <;> simp [allSafe, h]

theorem allSafe_append (a : Audio) (xs ys : List Effect) :
    allSafe a (xs ++ ys) = (allSafe a xs && allSafe (run a xs) ys) := by
  induction xs generalizing a with
  | nil => cases h : a.safe <;> simp [allSafe, run, h, allSafe_unsafe]
  | cons f fs ih => simp [allSafe, run, ih, Bool.and_assoc]

theorem run_append (a : Audio) (xs ys : List Effect) : run a (xs ++ ys) = run (run a xs) ys := by
  induction xs generalizing a with
  | nil => rfl
  | cons f fs ih => exact ih _

theorem data_inert (a : Audio) (d : List Effect) (hd : ∀ f ∈ d, isData f = true) :
    run a d = a ∧ allSafe a d = a.safe := by
  induction d with
  | nil => exact ⟨rfl, rfl⟩
  | cons f fs ih =>
    have hf := hd f (by simp)
    have hrest := ih (fun g hg => hd g (by simp [hg]))
    have : apply a f = a := by cases f <;> simp_all [isData, apply]
    constructor <;> simp [run, allSafe, this, hrest.1, hrest.2]

/-- Each entry sequence, from any safe hardware, stays safe at every moment and
ends exactly where its phase says. -/
theorem entry_safe (a : Audio) (ha : a.safe = true) (p : Phase) (t : Text) :
    allSafe a (entryOf p t) = true ∧ run a (entryOf p t) = audioOf p := by
  obtain ⟨s, m, l, k⟩ := a
  cases p <;>
    cases s <;> cases m <;> cases l <;> cases k <;>
    simp_all [entryOf, allSafe, run, apply, Audio.safe, audioOf, quietFx, hearFx, standbyFx, talkFx]

theorem entry_ne_nil (p : Phase) (t : Text) : entryOf p t ≠ [] := by
  cases p <;> simp [entryOf, quietFx, hearFx, standbyFx, talkFx]

theorem audioOf_safe (p : Phase) : (audioOf p).safe = true := by
  cases p <;> rfl

/-- **Never speaks and listens at once.** Whatever the phone's audio is doing,
as long as the microphone and speaker are not already both on, no step turns
them on together, not even for a moment between two of its effects; and the
recogniser never runs without the microphone. When a step moves the audio at
all, it leaves it exactly as its new phase says. -/
theorem never_speaks_and_listens (s : State) (e : Event) (a : Audio) (ha : a.safe = true) :
    allSafe a (step s e).2 = true ∧
      ((step s e).2 ≠ [] → run a (step s e).2 = audioOf (step s e).1.phase) := by
  rcases step_good s e with ⟨h1, _⟩ | ⟨d, t, hd, h⟩
  · rw [h1]; exact ⟨by simpa [allSafe] using ha, fun h => absurd rfl h⟩
  · have hi := data_inert a d hd
    have he := entry_safe a ha (step s e).1.phase t
    rw [h, allSafe_append, run_append, hi.1, hi.2, ha, he.1, he.2]
    exact ⟨rfl, fun _ => rfl⟩

/-- The same over any run of events: starting from what its phase holds, the
audio is safe at every moment and always matches the current phase. -/
theorem trace_never_speaks_and_listens (s : State) (es : List Event) :
    allSafe (audioOf s.phase) (runAll s es).2 = true ∧
      run (audioOf s.phase) (runAll s es).2 = audioOf (runAll s es).1.phase := by
  induction es generalizing s with
  | nil => exact ⟨audioOf_safe _, rfl⟩
  | cons e es ih =>
    have hs := never_speaks_and_listens s e (audioOf s.phase) (audioOf_safe _)
    have hend : run (audioOf s.phase) (step s e).2 = audioOf (step s e).1.phase := by
      rcases step_good s e with ⟨h1, h2⟩ | _
      · rw [h1, h2]; rfl
      · by_cases hn : (step s e).2 = []
        · rcases step_good s e with ⟨_, h2⟩ | ⟨d, t, _, h⟩
          · rw [hn, h2]; rfl
          · rw [h] at hn; exact absurd (List.append_eq_nil_iff.mp hn).2 (entry_ne_nil _ _)
        · exact hs.2 hn
    have := ih (step s e).1
    simp only [runAll, allSafe_append, run_append, hs.1, hend, this.1, this.2, Bool.true_and, and_self]


/-! ## Words in progress live only in `listening` -/

def Inv (s : State) : Prop := s.heard ≠ "" → isListening s.phase = true

theorem free_inv (s : State) (hi : Inv s) (hf : free s = true) : s.heard = "" := by
  unfold free at hf; unfold Inv at hi
  by_cases h : s.heard = ""
  · exact h
  · have := hi h; cases hp : s.phase <;> simp_all [isListening]

theorem finish_heard (s : State) (p : Purpose) : (finish s p).1.heard = "" := by
  obtain ⟨d, x, _, h | h⟩ := finish_form s p <;> rw [h, prefixFx_fst]
  · exact settle_heard x
  · rfl

theorem step_inv (s : State) (e : Event) (h : Inv s) : Inv (step s e).1 := by
  unfold step
  split <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered, onTurnStarted, onTurnFinished, onAsked,
    onAskClosed]) <;> (repeat' split) <;>
    simp_all [Inv, settle_heard, finish_heard, prefixFx_fst, onTap, onHearingFailed, onDelivered, onNotDelivered,
      onTurnStarted, onTurnFinished, onAsked, onAskClosed, pause, turnOffState, speak, listen, standby, isListening]


/-- Every state voice mode can reach, from off, satisfies `Inv`. -/
theorem runAll_inv (s : State) (h : Inv s) (es : List Event) : Inv (runAll s es).1 := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (step_inv s e h)

theorem reachable_inv (es : List Event) : Inv (runAll {} es).1 :=
  runAll_inv {} (fun h => absurd rfl h) es

/-! ## 2. No lost words -/

/-- The words an effect carries away: sent, used as an answer, or kept as a draft. -/
def kept : Effect → Option Text
  | .send _ _ w | .decide _ _ _ w | .answer _ _ _ w | .draft _ w => some w
  | _ => none

theorem settle_kept (s : State) : (settle s).2.filterMap kept = [] := by
  unfold settle; split
  · simp [speak, talkFx, kept]
  · split
    · simp [speak, talkFx, kept]
    · split
      · simp [standby, standbyFx, kept]
      · split
        · simp [standby, standbyFx, kept]
        · simp [listen, hearFx, kept]

attribute [local simp] prefixFx_fst prefixFx_snd settle_heard settle_chat settle_nextId settle_kept

/-- **No lost words.** In every step, the words heard so far either stay where
they are (still listening, the same words, or the recogniser revising them), or
leave in exactly one effect that carries exactly them: sent, used as an answer,
or kept as a draft. Nothing carries words that were not heard. -/
theorem no_lost_words (s : State) (e : Event) (hi : Inv s) :
    let r := step s e
    (r.2.filterMap kept = [] ∧
      (s.heard ≠ "" → isListening r.1.phase = true ∧ (r.1.heard = s.heard ∨ ∃ ep t, e = .heard ep t))) ∨
    (s.heard ≠ "" ∧ r.2.filterMap kept = [s.heard] ∧ r.1.heard = "") := by
  by_cases hh : s.heard = "" <;>
  unfold step <;>
  split <;> (try have hf := free_inv s hi) <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered, onTurnStarted, onTurnFinished, onAsked,
    onAskClosed, finish, use, judge]) <;> (repeat' split) <;>
    simp_all [Inv, kept, pause, turnOffState, speak, listen, standby, isListening, keepHeard, quietFx, hearFx,
      standbyFx, talkFx]


/-! ## 3. Nothing sends by itself -/

/-- Effects that act on the person's behalf: a message, an approval decision or an answer. -/
def isSend : Effect → Bool
  | .send .. | .decide .. | .answer .. => true
  | _ => false

theorem settle_sends (s : State) : (settle s).2.filter isSend = [] := by
  unfold settle; split
  · simp [speak, talkFx, isSend]
  · split
    · simp [speak, talkFx, isSend]
    · split
      · simp [standby, standbyFx, isSend]
      · split
        · simp [standby, standbyFx, isSend]
        · simp [listen, hearFx, isSend]

attribute [local simp] settle_sends

/-- **Nothing sends by itself.** A message, an approval decision or an answer
only ever leaves when the person finished speaking (the pause after their words,
or their tap), while listening, with words heard, and it carries exactly those
words. Silence with nothing said, reading aloud, an interruption, the network,
the agent and the app's lifecycle never send anything. -/
theorem nothing_sends_by_itself (s : State) (e : Event) (hi : Inv s) :
    ∀ f ∈ (step s e).2.filter isSend,
      (e = .silence s.epoch ∨ e = .tap) ∧ isListening s.phase = true ∧ s.heard ≠ "" ∧ kept f = some s.heard := by
  by_cases hh : s.heard = "" <;>
  unfold step <;>
  split <;> (try have hf := free_inv s hi) <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered,
    onTurnStarted, onTurnFinished, onAsked, onAskClosed, finish, use, judge]) <;> (repeat' split) <;>
    simp_all [Inv, kept, isSend, pause, turnOffState, speak, listen, standby, isListening, keepHeard, quietFx, hearFx,
      standbyFx, talkFx]
    <;> (try (intro a ha; have hd := settle_no_data _ a ha; cases a <;> simp_all [isData]))

/-! ## No message is sent twice -/

def sendIds (fx : List Effect) : List Nat :=
  fx.filterMap fun | .send _ id _ => some id | _ => none

theorem settle_sendIds (s : State) : sendIds (settle s).2 = [] := by
  unfold sendIds
  rw [List.filterMap_eq_nil_iff]
  intro f hf
  have := settle_no_data s f hf
  cases f <;> simp_all [isData]

attribute [local simp] settle_sendIds

/-- Each step sends at most one message, numbered with the state's next id,
and moves the next id past it. Ids never go back, even when voice mode is
turned off and on again. -/
theorem step_ids (s : State) (e : Event) :
    (sendIds (step s e).2 = [] ∧ (step s e).1.nextId = s.nextId) ∨
      (sendIds (step s e).2 = [s.nextId] ∧ (step s e).1.nextId = s.nextId + 1) := by
  by_cases hh : s.heard = "" <;>
  unfold step <;>
  split <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered,
    onTurnStarted, onTurnFinished, onAsked, onAskClosed, finish, use, judge]) <;> (repeat' split) <;>
    simp_all [sendIds, pause, turnOffState, speak, listen, standby, keepHeard, quietFx, hearFx, standbyFx, talkFx]
    <;> (try (intro a ha; have hd := settle_no_data _ a ha; cases a <;> simp_all [isData]))

/-- **Every message is sent once.** Over any run of events, the ids of the
messages sent are consecutive and all different, so no utterance is sent twice.
The network retrying a message reuses its id, which the Mac delivers once. -/
theorem sent_once (s : State) (es : List Event) :
    ∃ k, sendIds (runAll s es).2 = List.range' s.nextId k ∧ (runAll s es).1.nextId = s.nextId + k := by
  induction es generalizing s with
  | nil => exact ⟨0, rfl, rfl⟩
  | cons e es ih =>
    obtain ⟨k, hk, hn⟩ := ih (step s e).1
    have happ : ∀ xs ys, sendIds (xs ++ ys) = sendIds xs ++ sendIds ys := by
      intro xs ys; simp [sendIds, List.filterMap_append]
    rcases step_ids s e with ⟨h1, h2⟩ | ⟨h1, h2⟩
    · refine ⟨k, ?_, ?_⟩
      · simp only [runAll, happ, h1, hk, h2, List.nil_append]
      · simp only [runAll, hn, h2]
    · refine ⟨k + 1, ?_, ?_⟩
      · simp only [runAll, happ, h1, hk, h2, List.range'_succ, List.singleton_append]
      · simp only [runAll, hn, h2]; omega

theorem sent_once_nodup (s : State) (es : List Event) : (sendIds (runAll s es).2).Nodup := by
  obtain ⟨k, hk, _⟩ := sent_once s es
  rw [hk]; exact List.nodup_range' (s := s.nextId) (n := k)


/-! ## 4. Always recovers -/

/-- **Turning voice mode off always works.** From any state, turning it off
lands in `off`, which holds no microphone, recogniser, speaker or audio
session; the words being spoken, if any, are kept as a draft, and the last
effects release everything in order. -/
theorem turn_off_releases (s : State) :
    (step s .turnOff).1.phase = .off ∧ audioOf (step s .turnOff).1.phase = ⟨false, false, false, false⟩ ∧
      (s.phase ≠ .off → (step s .turnOff).2 = keepHeard s ++ quietFx) := by
  cases hp : s.phase <;> simp [step, hp, turnOffState, audioOf]

/-- **An interruption ends in a working state.** When a call, Siri or lost
headphones paused voice mode, the end of the interruption, a tap (on screen or
on the headphones) or coming back to the app each resume it: reading, listening,
or waiting on the agent, never still paused and never off. -/
theorem recovers_after_interruption (s : State) (h : s.phase = .paused) (e : Event)
    (he : e = .interruptionEnded ∨ e = .tap ∨ e = .foreground) : Settled (step s e).1.phase := by
  rcases he with rfl | rfl | rfl <;> simp [step, h, onTap] <;> exact (settle_shaped s).1

/-- Voice mode is only ever paused by an interruption or by the recogniser
failing three times in a row with nothing heard; nothing else stops it halfway. -/
theorem settle_not_paused (s : State) : (settle s).1.phase ≠ .paused := by
  have := (settle_shaped s).1; intro h; rw [h] at this; exact this

theorem finish_not_paused (s : State) (p : Purpose) : (finish s p).1.phase ≠ .paused := by
  have := (finish_shaped s p).1; intro h; rw [h] at this; exact this

theorem paused_only_by_interruption (s : State) (e : Event) (h : (step s e).1.phase = .paused) :
    s.phase = .paused ∨ e = .interrupted ∨ ∃ ep, e = .hearingFailed ep := by
  revert h
  unfold step
  split <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered,
    onTurnStarted, onTurnFinished, onAsked, onAskClosed]) <;> (repeat' split) <;>
    simp_all [pause, turnOffState, speak, listen, standby, settle_not_paused, finish_not_paused]

/-! ## 5. Only the open chat -/

def effChat : Effect → Option Chat
  | .send c .. | .decide c .. | .answer c .. | .draft c .. => some c
  | _ => none

/-- **Other chats are ignored.** Replies, approvals and questions from any chat
other than the one voice mode was started in change nothing and do nothing. -/
theorem other_chats_ignored (s : State) (c : Chat) (h : c ≠ s.chat) (turn : String) (reply : Text) (p : Prompt) :
    step s (.turnStarted c) = (s, []) ∧ step s (.turnFinished c turn reply) = (s, []) ∧
      step s (.asked c p) = (s, []) ∧ step s (.askClosed c) = (s, []) := by
  cases hp : s.phase <;> simp [step, hp, h]

/-- While voice mode is on, it stays bound to its chat. -/
theorem chat_fixed (s : State) (e : Event) (h : s.phase ≠ .off) : (step s e).1.chat = s.chat := by
  revert h
  unfold step
  split <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered,
    onTurnStarted, onTurnFinished, onAsked, onAskClosed, finish, use, judge]) <;> (repeat' split) <;>
    simp_all [pause, turnOffState, speak, listen, standby]

/-- **Everything said goes to the open chat.** Every message, decision, answer
and draft a step emits is for the chat voice mode was started in. -/
theorem effects_for_open_chat (s : State) (e : Event) :
    ∀ c ∈ (step s e).2.filterMap effChat, c = s.chat := by
  by_cases hh : s.heard = "" <;>
  unfold step <;>
  split <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered,
    onTurnStarted, onTurnFinished, onAsked, onAskClosed, finish, use, judge]) <;> (repeat' split) <;>
    simp_all [effChat, pause, turnOffState, speak, listen, standby, keepHeard, quietFx, hearFx, standbyFx, talkFx]
    <;> (try (intro c a ha; have hd := settle_no_data _ a ha; cases a <;> simp_all [isData]))
    <;> (try (intro a ha; have hd := settle_no_data _ a ha; cases a <;> simp_all [isData]))

/-! ## 6. Approvals need a clear yes -/

theorem stale_approval (s : State) (id : String) :
    stale s (.approval id) = false ↔ (s.prompt.map (·.purpose) = some (.approval id) ∧ s.promptRead = true) := by
  unfold stale
  cases hq : s.prompt <;> cases hr : s.promptRead <;> simp_all

def isAllow : Effect → Bool
  | .decide _ _ .allow _ => true
  | _ => false

/-- **Allowing needs a clear yes.** An approval is only ever allowed by words
whose verdict is a clear yes, said while listening for that very approval, after
it was read aloud, and still open. Anything unclear is kept as a draft and the
approval is asked again; it is never allowed. -/
theorem approvals_need_clear_yes (s : State) (e : Event) :
    ∀ f ∈ (step s e).2.filter isAllow, ∃ id,
      f = .decide s.chat id .allow s.heard ∧ verdict s.heard = .allow ∧ s.phase = .listening (.approval id) ∧
        s.prompt.map (·.purpose) = some (.approval id) ∧ s.promptRead = true := by
  by_cases hh : s.heard = "" <;>
  unfold step <;>
  split <;> (try simp only [onTap, onHearingFailed, onDelivered, onNotDelivered,
    onTurnStarted, onTurnFinished, onAsked, onAskClosed, finish, use, judge]) <;> (repeat' split) <;>
    simp_all [isAllow, stale_approval, pause, turnOffState, speak, listen, standby, keepHeard, quietFx, hearFx, standbyFx,
      talkFx]
    <;> (try (intro a ha; have hd := settle_no_data _ a ha; cases a <;> simp_all [isData]))

/-- A clear yes is one of a few whole answers, with no word of refusal in it. -/
theorem verdict_allow (t : Text) (h : verdict t = .allow) :
    words t ∈ allowPhrases ∧ ∀ w ∈ words t, w ∉ denyWords := by
  simp [verdict] at h
  by_cases h1 : ∃ x, x ∈ words t ∧ x ∈ denyWords
  · simp [h1] at h
  · by_cases h2 : words t ∈ allowPhrases
    · exact ⟨h2, fun w hw hd => h1 ⟨w, hw, hd⟩⟩
    · simp [h1, h2] at h

/-! The same answers the Swift tests check (`VoiceModeTests.testVerdicts`). -/
#guard verdict "Allow." == .allow
#guard verdict "yes" == .allow
#guard verdict "Yes, allow it" == .allow
#guard verdict "Go ahead!" == .allow
#guard verdict "no" == .deny
#guard verdict "Don't allow it" == .deny
#guard verdict "allow, no wait" == .deny
#guard verdict "Deny" == .deny
#guard verdict "yes but not on staging" == .deny
#guard verdict "always allow" == .unclear
#guard verdict "yes but use the local copy" == .unclear
#guard verdict "what is the command" == .unclear
#guard verdict "" == .unclear
#guard verdict "allowed" == .unclear
#guard choose "only bright ones" ["All of them", "Only bright ones", "None"] == some "Only bright ones"
#guard choose "the bright ones" ["All of them", "Only bright ones", "None"] == none

end Voice
