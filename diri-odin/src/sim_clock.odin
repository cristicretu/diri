package diri

// Deterministic virtual-time clock, seeded PRNG, and discrete-event scheduler.
//
// Lets stateful loops (reconnect backoff, liveness probes, lazy holds, periodic daemon sweeps)
// simulate minutes or hours of wall time in microseconds with zero `time.sleep` calls and
// bit-for-bit reproducible schedules.

import "core:time"

// Monotonic virtual clock. Starts at 1 s by default so `sim_clock_tick` is never the zero
// `time.Tick{}` sentinel used across Diri to mean "unset".
Sim_Clock :: struct {
	now_ns:         i64,
	epoch_unix_sec: i64,
}

sim_clock_init :: proc(start_ms: i64 = 1000, epoch_unix_sec: i64 = 1_700_000_000) -> Sim_Clock {
	return Sim_Clock{
		now_ns         = max(i64(1), start_ms) * i64(time.Millisecond),
		epoch_unix_sec = epoch_unix_sec,
	}
}

sim_clock_tick :: proc(c: ^Sim_Clock) -> time.Tick {
	return time.Tick{_nsec = c.now_ns}
}

sim_clock_ms :: proc(c: ^Sim_Clock) -> i64 {
	return c.now_ns / i64(time.Millisecond)
}

sim_clock_unix :: proc(c: ^Sim_Clock) -> i64 {
	return c.epoch_unix_sec + c.now_ns / i64(time.Second)
}

sim_clock_advance_ns :: proc(c: ^Sim_Clock, delta_ns: i64) {
	if delta_ns > 0 do c.now_ns += delta_ns
}

sim_clock_advance_ms :: proc(c: ^Sim_Clock, delta_ms: i64) {
	if delta_ms > 0 do c.now_ns += delta_ms * i64(time.Millisecond)
}

sim_clock_advance_sec :: proc(c: ^Sim_Clock, delta_sec: i64) {
	if delta_sec > 0 do c.now_ns += delta_sec * i64(time.Second)
}

// Seeded splitmix64 PRNG so jittered retry simulations replay identically.
Sim_Rng :: struct {
	state: u64,
}

sim_rng_init :: proc(seed: u64) -> Sim_Rng {
	return Sim_Rng{state = seed != 0 ? seed : 0x9E3779B97F4A7C15}
}

sim_rng_u64 :: proc(r: ^Sim_Rng) -> u64 {
	r.state += 0x9E3779B97F4A7C15
	z := r.state
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

sim_rng_range :: proc(r: ^Sim_Rng, span: int) -> int {
	if span <= 0 do return 0
	return int(sim_rng_u64(r) % u64(span))
}

// ── Discrete-event virtual-time loop ─────────────────────────────────────────

Sim_Task_Id :: distinct u64

Sim_Event :: struct {
	id:        Sim_Task_Id,
	due_ns:    i64,
	seq:       u64,
	tag:       string,
	ctx:       rawptr,
	cb:        proc(loop: ^Sim_Loop, ev: ^Sim_Event),
	cancelled: bool,
}

Sim_Loop :: struct {
	clock:    Sim_Clock,
	rng:      Sim_Rng,
	events:   [dynamic]Sim_Event,
	next_seq: u64,
	fired:    int,
}

sim_loop_init :: proc(l: ^Sim_Loop, seed: u64 = 1, start_ms: i64 = 1000, epoch_unix_sec: i64 = 1_700_000_000) {
	l^ = {}
	l.clock = sim_clock_init(start_ms, epoch_unix_sec)
	l.rng = sim_rng_init(seed)
}

sim_loop_destroy :: proc(l: ^Sim_Loop) {
	delete(l.events)
	l^ = {}
}

sim_loop_at_ns :: proc(
	l: ^Sim_Loop,
	due_ns: i64,
	tag: string,
	cb: proc(loop: ^Sim_Loop, ev: ^Sim_Event),
	ctx: rawptr = nil,
) -> Sim_Task_Id {
	l.next_seq += 1
	id := Sim_Task_Id(l.next_seq)
	append(&l.events, Sim_Event{
		id     = id,
		due_ns = max(due_ns, l.clock.now_ns),
		seq    = l.next_seq,
		tag    = tag,
		ctx    = ctx,
		cb     = cb,
	})
	return id
}

sim_loop_after_ms :: proc(
	l: ^Sim_Loop,
	delay_ms: i64,
	tag: string,
	cb: proc(loop: ^Sim_Loop, ev: ^Sim_Event),
	ctx: rawptr = nil,
) -> Sim_Task_Id {
	return sim_loop_at_ns(l, l.clock.now_ns + max(i64(0), delay_ms) * i64(time.Millisecond), tag, cb, ctx)
}

sim_loop_cancel :: proc(l: ^Sim_Loop, id: Sim_Task_Id) -> bool {
	for &ev in l.events {
		if ev.id == id && !ev.cancelled {
			ev.cancelled = true
			return true
		}
	}
	return false
}

// Picks the earliest live event (breaking identical-timestamp ties deterministically by `seq`).
@(private = "file")
sim_loop_next_index :: proc(l: ^Sim_Loop) -> int {
	best := -1
	for &ev, i in l.events {
		if ev.cancelled do continue
		if best < 0 || ev.due_ns < l.events[best].due_ns || (ev.due_ns == l.events[best].due_ns && ev.seq < l.events[best].seq) {
			best = i
		}
	}
	return best
}

// Advances virtual time to the next scheduled event and executes it.
sim_loop_step :: proc(l: ^Sim_Loop) -> bool {
	idx := sim_loop_next_index(l)
	if idx < 0 do return false
	ev := l.events[idx]
	unordered_remove(&l.events, idx)
	if ev.due_ns > l.clock.now_ns do l.clock.now_ns = ev.due_ns
	l.fired += 1
	if ev.cb != nil do ev.cb(l, &ev)
	return true
}

// Runs all events due on or before `target_ms`, then advances virtual time to `target_ms`.
sim_loop_run_until_ms :: proc(l: ^Sim_Loop, target_ms: i64, max_steps := 100_000) -> int {
	target_ns := target_ms * i64(time.Millisecond)
	ran := 0
	for ran < max_steps {
		idx := sim_loop_next_index(l)
		if idx < 0 || l.events[idx].due_ns > target_ns do break
		if !sim_loop_step(l) do break
		ran += 1
	}
	if target_ns > l.clock.now_ns do l.clock.now_ns = target_ns
	return ran
}

// Drains all queued events up to `max_steps` (guard against infinite rescheduling).
sim_loop_run_all :: proc(l: ^Sim_Loop, max_steps := 100_000) -> int {
	ran := 0
	for ran < max_steps && sim_loop_step(l) {
		ran += 1
	}
	return ran
}
