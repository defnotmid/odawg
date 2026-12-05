package odawg_render

import "base:runtime"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import work "deps:oplat/work"
import base "../base"
import device "../device"
import dsp "../dsp"
import song "../song"

// The engine streams a song: any block of samples, in order, from wherever
// it was put. It walks the song's routing (song.nodes, song.edges) in an
// order computed once, every node after everything feeding it: a voice
// group renders its track's voices of its notes (song.groups: a track
// sounding many voices at once has several, side by side), a track sums its
// groups and runs its strip (its chain, its fader), a part, a return or a
// bus sums its inputs and runs its chain, the master sums its inputs and
// masters them. Its state is tables sized once from the song: per group a
// pool of voice slots (as many as its notes ever sound at once, one for a
// mono device) and a cursor into its notes; per node its effect instances, a
// block, its lead and latency; per edge a delay line where paths of
// different latency meet. Nothing is allocated while it plays, and the
// samples never depend on the block sizes it is asked for, so a render is
// the stream from 0 and a preview, a scrub and a final render hear the
// same song.
//
// It renders a chunk at a time: every node its chunks' blocks in a row, each
// chunk once what feeds it has made it. On the caller's lanes (oplat's work:
// the engine starts no threads), a walk is a loop a lane, each taking
// whatever node's next chunk is ready, so nodes run ahead of the slowest, up
// to RING chunks past the last one taken (handed on, in order, as it is
// made); a loop sleeps only when no node can go on. A node's sound is its own
// state over its inputs, so which thread runs it, and when, changes nothing:
// any number of lanes, or one, gives the same stream.

BLOCK :: 1024 // what a track processes at a time (any size gives the same samples)
CHUNK_BLOCKS :: 8 // a node's blocks in a row before what it feeds reads them
CHUNK :: CHUNK_BLOCKS * BLOCK
RING :: 4 // a node's chunks held at once: how far it may run ahead of the last taken
// A worker's scratch: a track's block, its send, a discard (seeks, mutes), a
// choked note's.
SCRATCH :: 8 * BLOCK
// Samples a track stays awake past its tails' estimate (a reverb's last
// -60 dB).
DORMANT_MARGIN :: RATE / 10
SIDECHAIN_BLOCK :: 64 // the ducking gain steps on the song's own grid of these
MAX_POLYPHONY :: 256

Engine :: struct {
	song:      ^song.Song,
	env:       device.Voice_Env,
	tracks:    []Track_Run,
	groups:    []Group_Run, // per song.groups
	groups_at: int, // the first group's node
	voices:    []u8, // every group's slots, each its track's device's state size
	slot_at_byte: []int, // where each slot's state starts in voices
	slot_note: []i32, // the note a slot plays (-1: free)
	slot_at:   []i64, // samples of it played
	slot_choke: []i32, // samples left of a choked note's fade (0: not choked)
	slot_choke_len: []i32, // the fade's whole length
	slot_cut_at: []i64, // the song sample a choke cuts it at (max: none; a later note's pad that chokes its)
	note_end:  []i64, // per song.notes: where its sound ends (its start and tail), set by the group starting it, read by its track's strip (min: not started)
	fx:        []Fx_Run,
	fx_bytes:  []u8,
	// The routing: a run per node (song.nodes), the order they render in,
	// the buffer each holds for each chunk of the ring (-1: none, it wrote
	// nothing) and whether each block of it holds sound (CHUNK_BLOCKS a
	// chunk), and per edge (song.edges) its delay line (empty: none).
	nodes:     []Node_Run,
	order:     []i32,
	buffer_of: []i32, // per node and ring slot
	buffers:   Buffers,
	dirty:     []bool,
	edges:     []Edge_Run,
	rings:     []f32,
	cursor:    i64, // the song sample of the next output (a walk's first while it renders)
	ahead:     i64, // how far the nodes run ahead of it: the master's lookahead, primed at a seek
	join:      []i64, // per node: where a seek's walk starts it (the engine's: a walk empties its workers' temp memory)
	stopped:   bool, // lane 0's: a stop cut a walk short (its nodes are where they got to), so the next render seeks (exact) at the cursor first
	flow:      Flow,
	workers:   []^Worker, // scratch, one a loop (a lane's): more only when more lanes walk it than ever have
	graph_size: int, // a worker's graph scratch
	master:    Master_Run, // the song's master: its gain, chain, lookahead, what it measured
	no_master: bool, // its host runs the master itself, over what the engine gives in order
	stem_gain: []f32, // per stem (stem_count): its placement's level, so a stem is what the master hears of it
	// A stem's node runs `ahead + lead` ahead of the mix, so its stem is read
	// where the mix is: the samples of that lead its last chunks made, by
	// song sample (mod stem_size; l, then r, per stem), kept at every walk's
	// chunk, a seek's too.
	stem_tail: []f32,
	stem_size: i64,
	lanes:     Lanes,
	// What it plays of the song's values a host may change while it plays
	// (song.command_apply, then engine_sync): its own copies, so an edit to
	// the song never races a render, each reaching here through `edits` at
	// the start of a walk; and its own copy of the instruments (a lane or an
	// edit writes them).
	mix:       Mix,
	programs:  device.Programs,
	copies:    []Program_Copy, // the instruments voice groups play as their own (copies_init)
	lane_controls: []i32, // per group with copies, per lane of its track: the control it sets (into programs.controls; -1: not a control's)
	edits:     Edits,
	arena:     virtual.Arena,
}

// The values a command changes, as the engine plays them: each device's
// params, each track's fader, pan and mute, each edge's gain, each
// placement's level, the pads' levels. A level a command moves glides there.
Mix :: struct {
	params:     []device.Params, // per song.devices
	tracks:     []Track_Mix,
	edges:      []Level, // per song.edges: linear
	placements: []Level, // per song.placements: linear
	pad_gains:  [dynamic]song.Pad_Gain,
}

Track_Mix :: struct {
	gain:  Level, // linear
	pan:   Level,
	muted: bool,
}

// A level gliding from `from` to `to` over GLIDE samples from node sample
// `at` (an edit's: no click), else held at `to`.
Level :: struct {
	from, to: f64,
	at:       i64,
}

GLIDE :: RATE / 100 // 10 ms

level_at :: #force_inline proc(l: Level, t: i64) -> f64 {
	if t >= l.at + GLIDE {
		return l.to
	}
	if t <= l.at {
		return l.from
	}
	return l.from + (l.to - l.from) * f64(t - l.at) / GLIDE
}

// Whether it moves over n samples from t.
level_moving :: #force_inline proc(l: Level, t: i64, n: int) -> bool {
	return l.from != l.to && t < l.at + GLIDE && t + i64(n) > l.at
}

// Edits waiting for the next walk: a host's thread adds them (engine_sync),
// the engine applies them before it renders on (no node runs then). What
// they carry is copied from the song when they are made.
Edits :: struct {
	mutex:   sync.Mutex,
	pending: [dynamic]Edit,
	arena:   virtual.Arena, // what they carry (programs, pad gains)
}

Edit_Kind :: enum u8 {
	Track, // ref's fader (dB), pan, mute
	Edge, // ref's gain (linear)
	Placement, // ref's level (dB)
	Params, // device ref's params
	Pad_Gains, // the whole table
	Program, // program ref's rows: its nodes, mods, inputs, controls
	Master, // the master's gain (dB)
}

Edit :: struct {
	kind:     Edit_Kind,
	ref:      i32,
	value:    f64, // a level (a gain: a track's, an edge's, a placement's, the master's)
	pan:      f64,
	muted:    bool,
	params:   device.Params,
	pads:     []song.Pad_Gain,
	program:         device.Program,
	nodes:           []device.Graph_Node,
	mods:            []device.Mod, // from mods_at in Programs.mods
	mods_at:         i32,
	inputs:          []device.Graph_Input, // from inputs_at
	inputs_at:       i32,
	controls:        []device.Control_Row,
	layer_params:    []device.Layer_Param,
	layer_params_at: i32,
}

// The song's automation rows (song.automation) by what reads them: an
// effect instance (per Fx_Run), a track (its fader, pan and controls), an
// edge (a send), a placement's node (its level). Spans into rows.
Lanes :: struct {
	rows:       []i32,
	fx:         []base.Span,
	tracks:     []base.Span,
	edges:      []base.Span,
	placements: []base.Span,
}

// What one node's run of a chunk uses besides its own rows, a worker's own:
// the chunk (its slot in the ring, its first song sample, its samples, and
// whether the master runs: a seek's walk stops before it), its voices' lanes
// (the largest call of device.graph_run), its effects' scratch, its track
// scratch, the key the node hears (its key edges summed; nil: none) and its
// block, and a temp allocator, emptied after each node.
Worker :: struct {
	slot:       int,
	at:         i64,
	frames:     int,
	master:     bool,
	graph:      []f32,
	fx_scratch: ^device.Fx_Scratch,
	scratch:    []f32, // a discard (2 x BLOCK) at 4 x BLOCK, a choked note's at 6 x BLOCK
	keys:       []f32, // 2 x BLOCK
	gains:      []f32, // BLOCK: a moving level's per sample
	key_l, key_r: []f32,
	temp:       virtual.Arena,
	playing:    #soa[dynamic; device.MAX_LANES]Playing, // play_graphs' voices, cleared each call
}

// A voice play_graphs plays: its row, its slot, its program.
@(private)
Playing :: struct {
	voice: device.Graph_Voice,
	slot:  int,
	play:  i32,
}

// A walk's chunks through the nodes: per node the nodes feeding it and fed
// by it (the edges that aren't a loop's), how many of the walk's chunks it
// has made, and whether its next is queued; the queue; per ring slot the
// nodes still to make its chunk; the chunks taken. A loop takes a queued node,
// makes its next chunk, queues whatever that let go on, and takes the next
// chunk in order once every node has made it.
Flow :: struct {
	sources:    []i32, // by sources_of
	sources_of: []base.Span,
	feeds:      []i32, // by feeds_of
	feeds_of:   []base.Span,
	made:       []i32, // per node: the walk's chunks it has made
	queued:     []i32, // per node: 1 from queued until its chunk is made
	queue:      []i32, // the nodes queued (a ring of len(nodes))
	head, tail: int, // under mutex
	mutex:      sync.Mutex,
	left:       [RING]i32, // per slot: the nodes still to make its chunk
	taken:      i32, // the walk's chunks handed on
	taking:     i32, // 1 while a loop hands one on
	chunks:     int, // the walk's
	frames:     int,
	master:     bool,
	out:        Walk_Out, // the walk's while it walks, nowhere after
	progress:   sync.Futex, // bumped as anything moves on: idle loops wait on it
	stop:       bool, // a loop saw the walk's stop (atomic): every loop leaves
}

// The chunk buffers (2 x CHUNK each, the left then the right), shared: a
// node takes one for a chunk only when it may write in it, and every chunk's
// go back as the chunk is taken (everything has read it then), so what they
// hold is what sounds at once, never every node's. Slabs of BUFFER_SLAB,
// more only when more nodes than ever sound at once; the slabs' list has
// room for all there could be (RING a node), so it never moves.
Buffers :: struct {
	slabs: [dynamic][]f32, // the heap's
	free:  [dynamic]i32,
	mutex: sync.Mutex,
}

BUFFER_SLAB :: 16

// A node as the engine runs it. Its output runs `lead` samples ahead of the
// song cursor (what the lookahead of everything after it needs), its input
// `latency` more (its own chain's lookahead). An exact seek starts it `pre`
// samples early: its own effects' memory and that of everything after it.
Node_Run :: struct {
	chain:   base.Span, // into fx
	inputs:  base.Span, // into song.edges: what feeds it
	lead:    i64,
	latency: i64,
	pre:     i64,
	started: bool, // during an exact seek: rendering yet
	// Dormancy: past `awake_until` (an input sample) a node is silent and
	// does no work: a bus's or a return's chain once its input has been
	// silent for its tail, waking (reset) on the first sample of sound; a
	// track's once every started note's tail and its chain's are over and no
	// slot sounds, waking (its effects reset) where its next note starts. Both
	// edges come from the sound or the notes, never from where a block falls.
	awake_until: i64,
	tail:    i64,
	origin:  i64, // where its placement's clock starts (song samples): its effects run on its song's time
	placement: i32, // its placement (-1: none, a clip's): its song's tempo map is what its beats are on
}

// An edge whose paths' latencies differ: the source's output delayed to its
// destination's time (a ring per channel in `rings`).
Edge_Run :: struct {
	looped: bool, // it closes a loop: left out
	delay: i64,
	ring:  base.Span, // into rings: left, then right, each ring.count / 2 (a power of two)
	pos:   i64, // the source sample the ring's next write is
	sound: i64, // the source sample of the last sound written (the ring holds sound until it is read)
}

// What the master saw: the mix after its gain, before its chain, and the
// most its chain took off a block's peak.
Master_Stats :: struct {
	peak_before:    f32, // linear
	clipped_before: int, // samples past full scale
	reduction_db:   f32, // <= 0
}

// A track's strip: its voice groups summed (its node's inputs), then its
// chain and fader where it is awake (its node's awake_until, from its
// notes' tails, as its voices sound).
Track_Run :: struct {
	cursor:    i64, // the song sample of its next output (its node's latency, tail and awake_until are its chain's)
	next_note: i32, // into song.notes: the next to start (it wakes the strip)
	placement: i32, // its song's (song.node_placement; -1: a clip's): where it makes room
}

// A voice group's run (song.groups): the voices of its notes, in its slots.
Group_Run :: struct {
	cursor:    i64, // the song sample of its next output: its track's input's
	lane_cell: i64, // the automation cell its instrument's controls were last set for (-1: none yet)
	program:   i32, // what its voices play: its track's instrument's program, or its own copy of it
	copies:    base.Span, // into copies: its own (none: it plays its track's)
	controls:  base.Span, // into lane_controls: per lane of its track, its copy's control (none: the lanes' own)
	slots:     base.Span, // into voices
	next_note: i32, // into song.notes: the next of its to start
	stolen:    int, // notes that found no free slot (a finding)
}

Fx_Run :: struct {
	device: i32, // into song.devices
	state:  base.Span, // into fx_bytes
}

// Sizes the engine for a song and puts it at sample 0, its master mastered
// as `mastering` says (none: the song's own). One thread's call (one lane's,
// or a thread that is no lane): its own walks, the master's lookahead
// primed, run alone. What renders after it (engine_seek, engine_process,
// engine_stream) is lane code, a loop a lane each walk.
engine_init :: proc(e: ^Engine, s: ^song.Song, mastering := Mastering{}) -> bool {
	work.lane_alone()
	e.song = s
	e.env = song.voice_env(s)
	if len(s.nodes) == 0 {
		return false // its routing is built when it is composed (song_from_spec, mix_end)
	}
	if virtual.arena_init_growing(&e.arena) != nil {
		return false
	}
	context.allocator = virtual.arena_allocator(&e.arena)
	e.tracks = make([]Track_Run, len(s.tracks))
	e.groups = make([]Group_Run, len(s.groups))
	e.groups_at = int(song.node_index(s, {.Voices, 0}))
	slots_total, fx_total := 0, 0
	for g, gi in s.groups {
		run := &e.groups[gi]
		run.slots = {i32(slots_total), i32(min(song.track_polyphony(s, int(g.track), g), MAX_POLYPHONY))}
		slots_total += int(run.slots.count)
	}
	for nd, k in s.nodes {
		if nd.kind != .Master { // the master's chain runs in its Master_Run
			fx_total += int(song.node_chain(s, k).count)
		}
	}
	max_bufs := 0
	for prog in s.programs.programs {
		max_bufs = max(max_bufs, int(prog.bufs))
	}
	bytes_total, graph_total := 0, 0
	for g, gi in s.groups {
		p := s.params[s.tracks[g.track].instrument]
		bytes_total += int(e.groups[gi].slots.count) * device.voice_bytes(&p, &e.env)
		graph_total = max(graph_total, int(e.groups[gi].slots.count) * max_bufs * 2 * device.NODE_CHUNK)
	}
	e.voices, _ = mem.make_aligned([]u8, bytes_total, 16)
	e.slot_at_byte = make([]int, slots_total)
	{
		at := 0
		for g, gi in s.groups {
			p := s.params[s.tracks[g.track].instrument]
			size := device.voice_bytes(&p, &e.env)
			for k in e.groups[gi].slots.first ..< base.span_end(e.groups[gi].slots) {
				e.slot_at_byte[k] = at
				at += size
			}
		}
	}
	e.slot_note = make([]i32, slots_total)
	e.slot_at = make([]i64, slots_total)
	e.slot_choke = make([]i32, slots_total)
	e.slot_choke_len = make([]i32, slots_total)
	e.slot_cut_at = make([]i64, slots_total)
	e.note_end = make([]i64, len(s.notes))
	slice.fill(e.note_end, min(i64)) // none started (a keyswitch never is)
	e.fx = make([]Fx_Run, fx_total)
	// each node's effect instances and their state bytes, 16-aligned each
	e.nodes = make([]Node_Run, len(s.nodes))
	bytes, fi := 0, 0
	for _, k in s.nodes {
		run := &e.nodes[k]
		run.placement = song.node_placement(s, k)
		if pl := run.placement; pl >= 0 {
			run.origin = base.samples_from_seconds(s.placements[pl].at)
		}
		first := fi
		c := s.nodes[k].kind == .Master ? base.Span{} : song.node_chain(s, k)
		for d in s.chain[c.first:base.span_end(c)] {
			p := song.params_largest(s, d) // its delay lines as long as a lane takes them
			size := (device.effect_size(s.devices[d], &p, &s.programs) + 15) &~ 15
			e.fx[fi] = {d, {i32(bytes), i32(size)}}
			bytes += size
			fi += 1
			if lat := device.DEVICE_TABLE[s.devices[d]].effect_latency; lat != nil {
				run.latency += i64(lat(&p))
			}
		}
		run.chain = {i32(first), i32(fi - first)}
	}
	e.fx_bytes, _ = mem.make_aligned([]u8, bytes, 16) // a row's voice is 16-aligned
	master_run_init(&e.master, s, mastering)
	for ti in 0 ..< len(s.tracks) {
		e.tracks[ti].placement = song.node_placement(s, ti)
	}
	e.stem_gain = make([]f32, stem_count(s))
	for &g, p in e.stem_gain {
		g = 1
		if pl := song.node_placement(s, len(s.tracks) + p); pl >= 0 {
			g = f32(s.placements[pl].gain)
		}
	}
	// the order, each node's inputs (the edges are sorted by where they go)
	loops: [dynamic]int
	e.order, loops = song.graph_order(s)
	looped := make([]bool, len(s.edges), context.temp_allocator)
	for i in loops {
		looped[i] = true // reported when the routing was built
	}
	for x, i in s.edges {
		if looped[i] {
			continue
		}
		inputs := &e.nodes[x.to].inputs
		if inputs.count == 0 {
			inputs.first = i32(i)
		}
		inputs.count = i32(i) - inputs.first + 1
	}
	// leads (backwards: each after everything it feeds), then each edge's
	// delay, where its source runs further ahead than its destination needs;
	// the master's own lookahead is primed at a seek, not led
	// (the master's chain runs in its Master_Run: its node has no latency)
	at_input := proc(e: ^Engine, s: ^song.Song, k: i32) -> i64 {
		return e.nodes[k].lead + e.nodes[k].latency
	}
	#reverse for k in e.order {
		for x, i in s.edges {
			if x.from == k && !looped[i] {
				e.nodes[k].lead = max(e.nodes[k].lead, at_input(e, s, x.to))
			}
		}
	}
	e.edges = make([]Edge_Run, len(s.edges))
	ring_total := 0
	for x, i in s.edges {
		if looped[i] {
			e.edges[i].looped = true
			continue
		}
		if d := e.nodes[x.from].lead - at_input(e, s, x.to); d > 0 {
			size := 1
			for size < int(d) + BLOCK {
				size *= 2
			}
			e.edges[i] = {delay = d, ring = {i32(ring_total), i32(2 * size)}}
			ring_total += 2 * size
		}
	}
	e.rings = make([]f32, ring_total)
	// room for the most any stem's node runs ahead of the mix
	stem_lead := i64(e.master.latency)
	for p in 0 ..< stem_count(s) {
		stem_lead = max(stem_lead, i64(e.master.latency) + e.nodes[len(s.tracks) + p].lead)
	}
	e.stem_size = 1
	for e.stem_size < stem_lead {
		e.stem_size *= 2
	}
	e.stem_tail = make([]f32, 2 * e.stem_size * i64(stem_count(s)))
	// an exact seek's start per node, and how long its chain rings
	pres := prerolls_from_song(s, e.order, looped, context.temp_allocator)
	for &nd, k in e.nodes {
		nd.pre = pres[k]
		nd.tail = i64(math.ceil(node_memory(s, k).state * RATE)) + DORMANT_MARGIN
	}
	e.buffer_of = make([]i32, RING * len(s.nodes))
	slice.fill(e.buffer_of, -1)
	// at most a buffer per node and slot: room for every slab that could be,
	// so growing never moves what a reader is looking through
	most := RING * len(s.nodes)
	e.buffers.slabs = make([dynamic][]f32, 0, (most + BUFFER_SLAB - 1) / BUFFER_SLAB, runtime.heap_allocator())
	e.buffers.free = make([dynamic]i32, 0, most + BUFFER_SLAB, runtime.heap_allocator())
	for _ in 0 ..< (RING * min(len(s.nodes), 32) + BUFFER_SLAB - 1) / BUFFER_SLAB {
		buffers_grow(&e.buffers)
	}
	e.dirty = make([]bool, RING * CHUNK_BLOCKS * len(s.nodes))
	e.join = make([]i64, len(s.nodes))
	// a worker to start with; a walk on more lanes adds theirs
	e.graph_size = graph_total
	workers_fit(e, 1)
	mix_init(e)
	e.master.scratch.env = &e.env
	if len(s.placement_tempo) > 0 {
		e.master.scratch.tempo = &s.placement_tempo[0] // the song's own (a mix's first)
	}
	lanes_init(e)
	copies_init(e)
	flow_init(e, looped)
	engine_seek(e, 0, false)
	return true
}

// At least `count` workers, a loop's each: new ones only when more lanes
// walk the engine than ever have, in its arena, and those it has stay where
// they are (a seek holds worker 0 across its walks).
@(private = "file")
workers_fit :: proc(e: ^Engine, count: int) {
	if count <= len(e.workers) {
		return
	}
	context.allocator = virtual.arena_allocator(&e.arena)
	workers := make([]^Worker, count)
	copy(workers, e.workers)
	for &w in workers[len(e.workers):] {
		w = new(Worker)
		w.graph = make([]f32, e.graph_size)
		w.fx_scratch = new(device.Fx_Scratch)
		w.fx_scratch.env = &e.env // what a Row plays: the engine's own instruments
		w.scratch = make([]f32, SCRATCH)
		w.keys = make([]f32, 2 * BLOCK)
		w.gains = make([]f32, BLOCK)
		_ = virtual.arena_init_growing(&w.temp)
		w.temp.flags = {.Single_Thread} // its worker's alone
	}
	e.workers = workers
}

// The engine's copies of what an edit changes, and of the instruments.
@(private = "file")
mix_init :: proc(e: ^Engine) {
	s := e.song
	m := &e.mix
	m.params = slice.clone(s.params[:])
	m.tracks = make([]Track_Mix, len(s.tracks))
	for t, ti in s.tracks {
		g := f64(t.gain)
		m.tracks[ti] = {gain = {g, g, 0}, pan = {t.pan, t.pan, 0}, muted = t.muted}
	}
	m.edges = make([]Level, len(s.edges))
	for x, i in s.edges {
		m.edges[i] = {f64(x.gain), f64(x.gain), 0}
	}
	m.placements = make([]Level, len(s.placements))
	for pl, i in s.placements {
		g := f64(pl.gain)
		m.placements[i] = {g, g, 0}
	}
	m.pad_gains = slice.clone_to_dynamic(s.pad_gains[:])
	e.programs = s.programs
	e.programs.programs = slice.clone_to_dynamic(s.programs.programs[:])
	e.programs.nodes = slice.clone_to_dynamic(s.programs.nodes[:])
	e.programs.mods = slice.clone_to_dynamic(s.programs.mods[:])
	e.programs.inputs = slice.clone_to_dynamic(s.programs.inputs[:])
	e.programs.controls = slice.clone_to_dynamic(s.programs.controls[:])
	e.programs.layer_params = slice.clone_to_dynamic(s.programs.layer_params[:])
	// what copies_init adds to
	e.programs.layers = slice.clone_to_dynamic(s.programs.layers[:])
	e.programs.control_targets = slice.clone_to_dynamic(s.programs.control_targets[:])
	e.env.programs = &e.programs
	e.edits.pending = make([dynamic]Edit, runtime.heap_allocator())
	_ = virtual.arena_init_growing(&e.edits.arena)
}

// What `row` (applied to the song: song.command_apply) changed, copied from
// the song now (on the host's thread, which edits it) and queued for the
// engine's next walk. A level glides there over GLIDE; an effect's or an
// instrument's value steps there. A lane on the same value still wins.
engine_sync :: proc(e: ^Engine, row: song.Command_Row) {
	s := e.song
	sync.mutex_lock(&e.edits.mutex)
	defer sync.mutex_unlock(&e.edits.mutex)
	carry := virtual.arena_allocator(&e.edits.arena)
	push :: proc(e: ^Engine, x: Edit) {append(&e.edits.pending, x)}
	tracks_of :: proc(s: ^song.Song, path: string) -> []int {
		part, _ := song.part_from_path(s, path)
		out := make([dynamic]int, context.temp_allocator)
		for t, ti in s.tracks {
			if part >= 0 && int(t.part) == part {
				append(&out, ti)
			}
		}
		return out[:]
	}
	switch row.kind {
	case .None:
	case .Part_Gain_Set, .Part_Gain_Step, .Part_Pan_Set, .Part_Mute_Set:
		for ti in tracks_of(s, row.path) {
			t := s.tracks[ti]
			push(e, {kind = .Track, ref = i32(ti), value = f64(t.gain), pan = t.pan, muted = t.muted})
		}
	case .Pad_Gain_Set, .Pad_Gain_Step:
		push(e, {kind = .Pad_Gains, pads = slice.clone(s.pad_gains[:], carry)})
	case .Param_Set:
		// the instrument's programs (its layers' and pads' too), whole
		done := make([dynamic]i32, context.temp_allocator)
		for ti in tracks_of(s, row.path) {
			program_reach(&s.programs, i32(s.params[s.tracks[ti].instrument][.Program]), &done, 0)
		}
		for pi in done {
			push(e, program_edit(s, pi, carry)) // edits_apply copies it to each group's copy of it too
		}
	case .Master_Gain_Set, .Master_Gain_Step:
		push(e, {kind = .Master, value = f64(s.master_gain)})
	case .Send_Set:
		for x, i in s.edges {
			if e.mix.edges[i].to != f64(x.gain) {
				push(e, {kind = .Edge, ref = i32(i), value = f64(x.gain)})
			}
		}
	case .Effect_Param_Set:
		for d in song.command_devices(s, row) {
			push(e, {kind = .Params, ref = d, params = s.params[d]})
		}
		// an effect row's option: its program, whole
		for pi in song.command_programs(s, song.command_rows(s, row)) {
			push(e, program_edit(s, pi, carry))
		}
	}
}

// Program pi as the song has it now (its nodes, the modulators and inputs
// they span, its controls), copied for the engine's next walk.
@(private = "file")
program_edit :: proc(s: ^song.Song, pi: i32, carry: mem.Allocator) -> Edit {
	p := s.programs.programs[pi]
	x := Edit{kind = .Program, ref = pi, program = p}
	mods, inputs, params := program_blocks(&s.programs, pi)
	x.nodes = slice.clone(s.programs.nodes[p.nodes.first:base.span_end(p.nodes)], carry)
	x.mods, x.mods_at = slice.clone(s.programs.mods[mods.first:base.span_end(mods)], carry), mods.first
	x.inputs, x.inputs_at = slice.clone(s.programs.inputs[inputs.first:base.span_end(inputs)], carry), inputs.first
	x.layer_params, x.layer_params_at = slice.clone(s.programs.layer_params[params.first:base.span_end(params)], carry), params.first
	x.controls = slice.clone(s.programs.controls[p.controls.first:base.span_end(p.controls)], carry)
	return x
}

// What program pi's nodes and layers span of the tables they index: its
// modulators, its inputs, its layers' params, each one block (none: count
// 0).
@(private = "file")
program_blocks :: proc(progs: ^device.Programs, pi: i32) -> (mods, inputs, layer_params: base.Span) {
	grow :: proc(b: ^base.Span, sp: base.Span) {
		if sp.count == 0 {
			return
		}
		if b.count == 0 {
			b^ = sp
			return
		}
		first := min(b.first, sp.first)
		b^ = {first, max(base.span_end(b^), base.span_end(sp)) - first}
	}
	p := progs.programs[pi]
	for n in progs.nodes[p.nodes.first:base.span_end(p.nodes)] {
		grow(&mods, n.mods)
		grow(&inputs, n.inputs)
	}
	for l in progs.layers[p.layers.first:base.span_end(p.layers)] {
		grow(&layer_params, l.params)
	}
	return
}

// Program and every program its layers play (and theirs), each once in
// out[from:].
@(private = "file")
program_reach :: proc(progs: ^device.Programs, program: i32, out: ^[dynamic]i32, from: int) {
	if program < 0 || slice.contains(out[from:], program) {
		return
	}
	append(out, program)
	p := progs.programs[program]
	for l in progs.layers[p.layers.first:base.span_end(p.layers)] {
		program_reach(progs, l.program, out, from)
	}
}

// The edits waiting, applied (at a walk's start: nothing renders).
@(private = "file")
edits_apply :: proc(e: ^Engine) {
	ed := &e.edits
	if !sync.mutex_try_lock(&ed.mutex) {
		return // a host adding one now: the next walk takes them
	}
	defer sync.mutex_unlock(&ed.mutex)
	if len(ed.pending) == 0 {
		return
	}
	glide :: proc(l: ^Level, to: f64, at: i64) {
		l^ = {level_at(l^, at), to, at}
	}
	m := &e.mix
	for x in ed.pending {
		switch x.kind {
		case .Track:
			at := e.cursor + e.ahead + e.nodes[x.ref].lead
			tm := &m.tracks[x.ref]
			glide(&tm.gain, x.value, at)
			glide(&tm.pan, x.pan, at)
			tm.muted = x.muted
		case .Edge:
			glide(&m.edges[x.ref], x.value, e.cursor + e.ahead + e.nodes[e.song.edges[x.ref].to].lead)
		case .Placement:
			glide(&m.placements[x.ref], x.value, e.cursor + e.ahead)
		case .Params:
			m.params[x.ref] = x.params
		case .Pad_Gains:
			clear(&m.pad_gains)
			append(&m.pad_gains, ..x.pads)
		case .Program:
			progs := &e.programs
			p := x.program
			progs.programs[x.ref] = p
			copy(progs.nodes[p.nodes.first:], x.nodes)
			copy(progs.mods[x.mods_at:], x.mods)
			copy(progs.inputs[x.inputs_at:], x.inputs)
			copy(progs.controls[p.controls.first:], x.controls)
			copy(progs.layer_params[x.layer_params_at:], x.layer_params)
			// and each group's copy of it, at the copy's places
			for c in e.copies {
				if c.of != x.ref {
					continue
				}
				q := copied_program(p, c)
				progs.programs[c.program] = q
				for n, k in x.nodes {
					progs.nodes[q.nodes.first + i32(k)] = copied_node(n, c)
				}
				copy(progs.mods[x.mods_at + c.mods:], x.mods)
				copy(progs.inputs[x.inputs_at + c.inputs:], x.inputs)
				copy(progs.layer_params[x.layer_params_at + c.layer_params:], x.layer_params)
			}
			for &g in e.groups {
				g.lane_cell = -1 // a lane on it sets it again
			}
		case .Master:
			if e.master.songs {
				e.master.gain_to = base.Gain(x.value)
			}
		}
	}
	clear(&ed.pending)
	virtual.arena_free_all(&ed.arena)
}

// The lanes by what reads them (counted, then filled).
@(private = "file")
lanes_init :: proc(e: ^Engine) {
	s := e.song
	l := &e.lanes
	l.fx = make([]base.Span, len(e.fx))
	l.tracks = make([]base.Span, len(s.tracks))
	l.edges = make([]base.Span, len(s.edges))
	l.placements = make([]base.Span, len(s.placements))
	for &g in e.groups {
		g.lane_cell = -1
	}
	if len(s.automation) == 0 {
		return
	}
	// each row's reader: its table and the slot in it
	Reader :: struct {
		table: ^[]base.Span,
		slot:  int,
	}
	readers := make([]Reader, len(s.automation), context.temp_allocator)
	controls := false
	for a, i in s.automation {
		r := Reader{slot = -1}
		switch a.kind {
		case .Track_Gain, .Track_Pan, .Control:
			r = {&l.tracks, int(a.kind == .Control ? a.track : a.ref)}
			controls ||= a.kind == .Control
		case .Param:
			for f, fi in e.fx {
				if f.device == a.ref {
					r = {&l.fx, fi}
				}
			}
		case .Effect_Control:
			// the effect row playing the program the control moves
			program := device.control_program(&s.programs, a.ref)
			for f, fi in e.fx {
				if device.DEVICE_TABLE[s.devices[f.device]].program && program >= 0 && i32(e.mix.params[f.device][.Program]) == program {
					r = {&l.fx, fi}
				}
			}
		case .Send:
			from, to := song.node_index(s, a.from), song.node_index(s, a.to)
			for x, xi in s.edges {
				if x.from == from && x.to == to && x.kind == .Audio {
					r = {&l.edges, xi}
				}
			}
		case .Placement_Gain:
			r = {&l.placements, int(a.ref)}
		}
		readers[i] = r
	}
	// sized, then filled: a table's spans in its slots' order
	count := 0
	for table in ([4]^[]base.Span{&l.fx, &l.tracks, &l.edges, &l.placements}) {
		for &sp, slot in table^ {
			sp.first = i32(count)
			for r in readers {
				if r.table == table && r.slot == slot {
					sp.count += 1
				}
			}
			count += int(sp.count)
		}
	}
	l.rows = make([]i32, count)
	filled := make([]i32, count, context.temp_allocator)
	for r, i in readers {
		if r.slot < 0 {
			continue
		}
		sp := r.table[r.slot]
		l.rows[sp.first + filled[sp.first]] = i32(i)
		filled[sp.first] += 1
	}
	_ = controls
}

// A copy of the engine's program `of` that a voice group plays as its own,
// at `program`: each of the original's blocks (its nodes, the modulators,
// inputs and layer params they span, its layers) so many rows on.
Program_Copy :: struct {
	of, program:                               i32,
	nodes, mods, inputs, layers, layer_params: i32,
}

// Each voice group but the first of a track whose instrument a lane moves
// plays its own copy of the instrument (its program and every program its
// layers play) and sets its own copy of each control the lanes move: what
// a lane writes as the group plays is the group's alone, so the track's
// groups render side by side. Counted, then made, once (from lanes_init's
// rows).
@(private = "file")
copies_init :: proc(e: ^Engine) {
	s := e.song
	progs := &e.programs
	Plan :: struct {
		group:    int,
		programs: base.Span, // into reached: what it copies, its instrument's program first
	}
	plans := make([dynamic]Plan, context.temp_allocator)
	reached := make([dynamic]i32, context.temp_allocator)
	programs, nodes, mods, inputs, layers, params, controls, targets, lanes := 0, 0, 0, 0, 0, 0, 0, 0, 0
	for g, gi in s.groups {
		run := &e.groups[gi]
		run.program = i32(s.params[s.tracks[g.track].instrument][.Program])
		if g.index == 0 || run.program < 0 || !track_has_controls(e, int(g.track)) {
			continue
		}
		first := len(reached)
		program_reach(progs, run.program, &reached, first)
		append(&plans, Plan{gi, {i32(first), i32(len(reached) - first)}})
		for pi in reached[first:] {
			p := progs.programs[pi]
			m, i, l := program_blocks(progs, pi)
			programs += 1
			nodes += int(p.nodes.count)
			layers += int(p.layers.count)
			mods += int(m.count)
			inputs += int(i.count)
			params += int(l.count)
		}
		rows := lane_rows(e, e.lanes.tracks[g.track])
		lanes += len(rows)
		for row in rows {
			if a := s.automation[row]; a.kind == .Control {
				controls += 1
				targets += int(progs.controls[a.ref].targets.count)
			}
		}
	}
	if len(plans) == 0 {
		return
	}
	reserve(&progs.programs, len(progs.programs) + programs)
	reserve(&progs.nodes, len(progs.nodes) + nodes)
	reserve(&progs.mods, len(progs.mods) + mods)
	reserve(&progs.inputs, len(progs.inputs) + inputs)
	reserve(&progs.layers, len(progs.layers) + layers)
	reserve(&progs.layer_params, len(progs.layer_params) + params)
	reserve(&progs.controls, len(progs.controls) + controls)
	reserve(&progs.control_targets, len(progs.control_targets) + targets)
	e.copies = make([]Program_Copy, programs)
	e.lane_controls = make([]i32, lanes)
	made, laned := 0, 0
	for plan in plans {
		run := &e.groups[plan.group]
		run.copies = {i32(made), plan.programs.count}
		for pi in reached[plan.programs.first:base.span_end(plan.programs)] {
			e.copies[made] = program_copy(progs, pi)
			made += 1
		}
		own := e.copies[run.copies.first:base.span_end(run.copies)]
		run.program = own[0].program
		// its copies' layers play its copies
		for c in own {
			q := progs.programs[c.program]
			for &l in progs.layers[q.layers.first:base.span_end(q.layers)] {
				for x in own {
					if l.program >= 0 && x.of == l.program {
						l.program = x.program
						break
					}
				}
			}
		}
		// the controls its lanes set, each target the copy's
		rows := lane_rows(e, e.lanes.tracks[s.groups[plan.group].track])
		run.controls = {i32(laned), i32(len(rows))}
		for row in rows {
			e.lane_controls[laned] = -1
			if a := s.automation[row]; a.kind == .Control {
				c := progs.controls[a.ref]
				first := i32(len(progs.control_targets))
				for k in c.targets.first ..< base.span_end(c.targets) {
					append(&progs.control_targets, target_copied(progs, own, progs.control_targets[k]))
				}
				c.targets.first = first
				e.lane_controls[laned] = i32(len(progs.controls))
				append(&progs.controls, c)
			}
			laned += 1
		}
	}
}

// Program pi copied to the end of each table (its layers still playing
// what the original's play: copies_init points them at its copies).
@(private = "file")
program_copy :: proc(progs: ^device.Programs, pi: i32) -> Program_Copy {
	p := progs.programs[pi]
	mods, inputs, params := program_blocks(progs, pi)
	c := Program_Copy{of = pi, program = i32(len(progs.programs))}
	at :: proc(table: int, sp: base.Span) -> i32 {return sp.count > 0 ? i32(table) - sp.first : 0}
	c.nodes, c.layers = at(len(progs.nodes), p.nodes), at(len(progs.layers), p.layers)
	c.mods, c.inputs, c.layer_params = at(len(progs.mods), mods), at(len(progs.inputs), inputs), at(len(progs.layer_params), params)
	for k in p.nodes.first ..< base.span_end(p.nodes) {
		append(&progs.nodes, copied_node(progs.nodes[k], c))
	}
	for k in mods.first ..< base.span_end(mods) {
		append(&progs.mods, progs.mods[k])
	}
	for k in inputs.first ..< base.span_end(inputs) {
		append(&progs.inputs, progs.inputs[k])
	}
	for k in params.first ..< base.span_end(params) {
		append(&progs.layer_params, progs.layer_params[k])
	}
	for k in p.layers.first ..< base.span_end(p.layers) {
		l := progs.layers[k]
		if l.params.count > 0 {
			l.params.first += c.layer_params
		}
		append(&progs.layers, l)
	}
	append(&progs.programs, copied_program(p, c))
	return c
}

// A program row, and a node of it, as copy c has them (a span of none
// stays where it was).
@(private = "file")
copied_program :: proc(p: device.Program, c: Program_Copy) -> device.Program {
	q := p
	if q.nodes.count > 0 {
		q.nodes.first += c.nodes
	}
	if q.layers.count > 0 {
		q.layers.first += c.layers
	}
	q.controls = {} // its knobs are its original's (a lane sets the copy's own: copies_init)
	return q
}

@(private = "file")
copied_node :: proc(n: device.Graph_Node, c: Program_Copy) -> device.Graph_Node {
	m := n
	if m.mods.count > 0 {
		m.mods.first += c.mods
	}
	if m.inputs.count > 0 {
		m.inputs.first += c.inputs
	}
	return m
}

// A control's target moved to the copies of what it reaches: its node, its
// modulator, its layer's param (a control reaches only its instrument's
// programs, all of them copied).
@(private = "file")
target_copied :: proc(progs: ^device.Programs, copies: []Program_Copy, t: device.Control_Target) -> device.Control_Target {
	has :: proc(sp: base.Span, i: i32) -> bool {return i >= sp.first && i < base.span_end(sp)}
	x := t
	node := false
	for c in copies {
		mods, _, params := program_blocks(progs, c.of)
		if has(progs.programs[c.of].nodes, t.node) {
			x.node, node = t.node + c.nodes, true
		}
		if t.mod >= 0 && has(mods, t.mod) {
			x.mod = t.mod + c.mods
		}
		if t.param >= 0 && has(params, t.param) {
			x.param = t.param + c.layer_params
		}
	}
	assert(node, "odawg: a control reaching past its instrument's programs")
	return x
}

// Group gi's track's instrument controls set from its lanes for the cell
// song sample `at` is in (once a cell), and what follows from them derived
// (each group of the track its own: copies_init).
@(private = "file")
track_lanes_apply :: proc(e: ^Engine, gi: int, at: i64) {
	s := e.song
	run := &e.groups[gi]
	ti := int(s.groups[gi].track)
	cell := song.automation_cell(at)
	if cell == run.lane_cell {
		return
	}
	run.lane_cell = cell
	moved := false
	for i, k in lane_rows(e, e.lanes.tracks[ti]) {
		a := s.automation[i]
		if a.kind == .Control {
			c := run.controls.count > 0 ? e.lane_controls[int(run.controls.first) + k] : a.ref
			device.control_apply(&e.programs, &e.programs.controls[c], song.automation_value(s, a, cell))
			moved = true
		}
	}
	if moved {
		device.program_derive(&e.programs, run.program)
	}
}

// Whether track ti has a lane on its instrument.
@(private = "file")
track_has_controls :: proc(e: ^Engine, ti: int) -> bool {
	for i in lane_rows(e, e.lanes.tracks[ti]) {
		if e.song.automation[i].kind == .Control {
			return true
		}
	}
	return false
}

@(private = "file")
lane_rows :: #force_inline proc(e: ^Engine, sp: base.Span) -> []i32 {
	return e.lanes.rows[sp.first:base.span_end(sp)]
}

// Where a piece from song sample `at` that may run `n` samples ends (in
// samples from at): at the next cell's edge when lanes step in it.
@(private = "file")
cell_piece :: #force_inline proc(at: i64, n: int, stepped: bool) -> int {
	if !stepped {
		return n
	}
	return int(min(i64(n), song.automation_cell(at) + song.AUTOMATION_CELL - at))
}

// A moving level (a level's lane, or the engine's `level` when lane < 0)
// over n samples from song sample `at`, in w.gains.
@(private = "file")
lane_gains :: proc(e: ^Engine, w: ^Worker, lane: i32, level: Level, at: i64, n: int) -> []f32 {
	g := w.gains[:n]
	if lane < 0 {
		for i in 0 ..< n {
			g[i] = f32(level_at(level, at + i64(i)))
		}
		return g
	}
	song.automation_values(e.song, e.song.automation[lane], at, g)
	return g
}

engine_destroy :: proc(e: ^Engine) {
	delete(e.edits.pending)
	virtual.arena_destroy(&e.edits.arena)
	for slab in e.buffers.slabs {
		delete(slab, runtime.heap_allocator())
	}
	delete(e.buffers.slabs)
	delete(e.buffers.free)
	for w in e.workers {
		virtual.arena_destroy(&w.temp)
	}
	virtual.arena_destroy(&e.arena)
	e^ = {}
}

@(private = "file")
buffers_grow :: proc(b: ^Buffers) {
	first := i32(len(b.slabs) * BUFFER_SLAB)
	append(&b.slabs, make([]f32, BUFFER_SLAB * 2 * CHUNK, runtime.heap_allocator()))
	for i := i32(BUFFER_SLAB) - 1; i >= 0; i -= 1 {
		append(&b.free, first + i)
	}
}

// A buffer for node k's chunk in the worker's slot, unless it holds one.
@(private = "file")
buffer_take :: proc(e: ^Engine, w: ^Worker, k: int) {
	at := &e.buffer_of[k * RING + w.slot]
	if at^ >= 0 {
		return
	}
	b := &e.buffers
	sync.mutex_lock(&b.mutex)
	if len(b.free) == 0 {
		buffers_grow(b)
	}
	at^ = pop(&b.free)
	sync.mutex_unlock(&b.mutex)
}

// Every buffer of ring slot `slot` back: its chunk was taken.
@(private = "file")
buffers_give :: proc(e: ^Engine, slot: int) {
	b := &e.buffers
	sync.mutex_lock(&b.mutex)
	for k in 0 ..< len(e.nodes) {
		at := &e.buffer_of[k * RING + slot]
		if at^ >= 0 {
			append(&b.free, at^)
			at^ = -1
		}
	}
	sync.mutex_unlock(&b.mutex)
}

// Each node's sources and feeds (by the edges that aren't a loop's).
@(private = "file")
flow_init :: proc(e: ^Engine, looped: []bool) {
	s := e.song
	f := &e.flow
	n := len(s.nodes)
	f.made = make([]i32, n)
	f.queued = make([]i32, n)
	f.queue = make([]i32, n)
	f.sources_of = make([]base.Span, n)
	f.feeds_of = make([]base.Span, n)
	for x, i in s.edges {
		if !looped[i] {
			f.sources_of[x.to].count += 1
			f.feeds_of[x.from].count += 1
		}
	}
	spans :: proc(of: []base.Span) -> []i32 {
		at: i32
		for &sp in of {
			sp.first = at
			at += sp.count
			sp.count = 0
		}
		return make([]i32, at)
	}
	f.sources = spans(f.sources_of)
	f.feeds = spans(f.feeds_of)
	for x, i in s.edges {
		if !looped[i] {
			src := &f.sources_of[x.to]
			f.sources[src.first + src.count] = x.from
			src.count += 1
			fd := &f.feeds_of[x.from]
			f.feeds[fd.first + fd.count] = x.to
			fd.count += 1
		}
	}
}

// Whether node k's next chunk can be made: within the walk and the ring
// (RING past what has been taken), everything feeding it made it.
@(private = "file")
flow_ready :: proc(e: ^Engine, k: int) -> bool {
	f := &e.flow
	c := sync.atomic_load(&f.made[k])
	if int(c) >= f.chunks || c >= sync.atomic_load(&f.taken) + RING {
		return false
	}
	sp := f.sources_of[k]
	for src in f.sources[sp.first:base.span_end(sp)] {
		if sync.atomic_load(&f.made[src]) <= c {
			return false
		}
	}
	return true
}

// Claims node k's next chunk if it is ready and no one has it yet. Whoever
// finds it not ready lets it go and looks again, so a chunk made meanwhile
// (whose maker found it still claimed) is never missed.
@(private = "file")
flow_claim :: proc(e: ^Engine, k: int) -> bool {
	f := &e.flow
	for {
		if _, ok := sync.atomic_compare_exchange_strong(&f.queued[k], 0, 1); !ok {
			return false
		}
		if flow_ready(e, k) {
			return true
		}
		sync.atomic_store(&f.queued[k], 0)
		if !flow_ready(e, k) {
			return false
		}
	}
}

// Queues node k's next chunk if it can be claimed, waking a loop for it.
@(private = "file")
flow_try :: proc(e: ^Engine, k: int) {
	if flow_claim(e, k) {
		flow_push(e, k)
	}
}

@(private = "file")
flow_push :: proc(e: ^Engine, k: int) {
	f := &e.flow
	sync.mutex_lock(&f.mutex)
	f.queue[f.tail % len(f.queue)] = i32(k)
	f.tail += 1
	sync.mutex_unlock(&f.mutex)
	flow_moved(f)
}

@(private = "file")
flow_moved :: proc(f: ^Flow) {
	sync.atomic_add(&f.progress, 1)
	sync.futex_signal(&f.progress)
}

// A loop of a walk, on worker w, until every chunk is taken: the next chunk
// in order handed on once made, else a node's next chunk (what the last one
// made ready, kept here: its own next, else the first it feeds; the rest
// queued for other loops), else asleep until something is queued or can be
// taken.
@(private = "file")
flow_loop :: proc(e: ^Engine, w: ^Worker) {
	f := &e.flow
	context.temp_allocator = virtual.arena_allocator(&w.temp)
	k := -1
	for {
		seen := sync.atomic_load(&f.progress)
		if flow_stopping(f) {
			return
		}
		if k < 0 && flow_take(e) {
			continue
		}
		if k < 0 {
			sync.mutex_lock(&f.mutex)
			if f.head < f.tail {
				k = int(f.queue[f.head % len(f.queue)])
				f.head += 1
			}
			sync.mutex_unlock(&f.mutex)
		}
		if k >= 0 {
			c := int(sync.atomic_load(&f.made[k]))
			flow_chunk(e, w, c)
			node_chunk(e, w, k)
			temp_reset(w)
			sync.atomic_add(&f.made[k], 1)
			sync.atomic_store(&f.queued[k], 0)
			done := sync.atomic_sub(&f.left[c % RING], 1) == 1
			next := flow_claim(e, k) ? k : -1
			fd := f.feeds_of[k]
			for d in f.feeds[fd.first:base.span_end(fd)] {
				if flow_claim(e, int(d)) {
					if next < 0 {
						next = int(d)
					} else {
						flow_push(e, int(d))
					}
				}
			}
			if done {
				flow_moved(f) // the chunk can be taken
			}
			k = next
			continue
		}
		if int(sync.atomic_load(&f.taken)) >= f.chunks {
			sync.futex_broadcast(&f.progress)
			return
		}
		sync.futex_wait(&f.progress, u32(seen))
	}
}

// Whether a walk's loops are to leave it: a stop (work.stopped) that the
// loop seeing it first tells every other loop, waking those asleep (their
// wait returns, the progress having moved) so each reaches the sync after.
@(private = "file")
flow_stopping :: proc(f: ^Flow) -> bool {
	if sync.atomic_load(&f.stop) {
		return true
	}
	if !work.stopped() {
		return false
	}
	sync.atomic_store(&f.stop, true)
	sync.atomic_add(&f.progress, 1)
	sync.futex_broadcast(&f.progress)
	return true
}

// Hands on the next chunk if every node has made it (one loop at a time, so
// in order); its ring slot is then free for the chunk RING on.
@(private = "file")
flow_take :: proc(e: ^Engine) -> bool {
	f := &e.flow
	c := int(sync.atomic_load(&f.taken))
	if c >= f.chunks || sync.atomic_load(&f.left[c % RING]) != 0 {
		return false
	}
	if _, ok := sync.atomic_compare_exchange_strong(&f.taking, 0, 1); !ok {
		return false
	}
	defer sync.atomic_store(&f.taking, 0)
	if int(sync.atomic_load(&f.taken)) != c {
		return false
	}
	take(e, c)
	buffers_give(e, c % RING)
	if c + RING < f.chunks {
		sync.atomic_store(&f.left[c % RING], i32(len(e.nodes)))
	}
	sync.atomic_add(&f.taken, 1)
	for k in e.order {
		flow_try(e, int(k))
	}
	flow_moved(f)
	return true
}

// A worker's temp memory emptied, when a node used it (emptying zeroes it).
@(private = "file")
temp_reset :: #force_inline proc(w: ^Worker) {
	if virtual.arena_total_used(&w.temp) > 0 {
		free_all(virtual.arena_allocator(&w.temp))
	}
}

// Chunk c of the walk, as a worker runs it.
@(private = "file")
flow_chunk :: proc(e: ^Engine, w: ^Worker, c: int) {
	w.slot = c % RING
	w.at = e.cursor + e.ahead + i64(c * CHUNK)
	w.frames = min(CHUNK, e.flow.frames - c * CHUNK)
	w.master = e.flow.master
}

// Puts the song at sample `at`: every track's notes sounding there are
// started and played up to it (chased), every node's effects reset to that
// moment. Exact: each node starts as far back as its effects' memory and
// that of everything after it need (a return as long as its reverb rings,
// the tracks feeding it that much earlier), and the song is walked from
// there, so what follows is what a stream from 0 would play; a scrub can
// skip that. Lane code: lane 0 starts the nodes, every lane walks; lane 0's
// `at` and `exact` are the ones read. A stop (lane 0's word on it as the
// seek starts, or a walk's cut) ends it: the engine is left at `at`, marked
// to seek there again before it renders.
engine_seek :: proc(e: ^Engine, at: i64, exact: bool) {
	lane, _ := work.lane_here()
	w := e.workers[0]
	context.temp_allocator = lane == 0 ? virtual.arena_allocator(&w.temp) : context.temp_allocator
	defer if lane == 0 {
		free_all(context.temp_allocator)
	}
	// Where each node joins the walk to `at`. A node with a lookahead (its
	// latency) or feeding one (its lead) joins that much early, so what its
	// lookahead reads at `at` was made, at a stream's start too (from before
	// sample 0: silence). Exact: as far back as its effects' memory and that
	// of everything after it need, never before a stream from 0 starts it.
	join := e.join
	Plan :: struct {
		to, from: i64, // lane 0's `at`, and where its walk starts
		cut:      bool, // stopped before it began
	}
	plan := Plan{to = at, from = at, cut = lane == 0 && work.stopped()}
	if lane == 0 && plan.cut {
		e.stopped, e.cursor = true, at
	} else if lane == 0 {
		e.stopped = false
		for nd, k in e.nodes {
			need := nd.lead + i64(nd.latency)
			join[k] = exact ? max(at - max(nd.pre, need), -need) : at - need
			plan.from = min(plan.from, join[k])
		}
		e.cursor, e.ahead = plan.from, 0
		for &nd in e.nodes {
			nd.started = false
		}
		slice.zero(e.stem_tail)
	}
	work.lane_broadcast(&plan)
	if plan.cut {
		return
	}
	to, from := plan.to, plan.from
	cut := false
	// nodes start in the walk's order: a track's groups before it (its strip
	// reads where the notes they start end)
	if from == to {
		if lane == 0 {
			for k in e.order {
				node_start(e, w, int(k))
			}
		}
	} else {
		// the walk to `to`, each node joining at the block its start falls in
		// (every lane counting the blocks itself: lane 0 moves the cursor)
		for c := from; c < to && !cut; {
			n := int(min(to - c, BLOCK))
			for k in e.order {
				if lane == 0 && !e.nodes[k].started && c + i64(n) > join[k] {
					node_start(e, w, int(k))
				}
			}
			cut = walk(e, n, false, {})
			c += i64(n)
		}
		// what needs no pre-roll joins at `to` itself (cut: the seek again will)
		if lane == 0 && !cut {
			for k in e.order {
				if !e.nodes[k].started {
					node_start(e, w, int(k))
				}
			}
		}
	}
	// the master takes the mix its latency ahead of what it puts out: prime
	// its lookahead with that much (its output then is its delay)
	if lane == 0 {
		master_run_reset(&e.master, to)
	}
	for left := e.no_master ? 0 : i64(e.master.latency); left > 0 && !cut; {
		n := int(min(left, BLOCK))
		cut = walk(e, n, true, {})
		left -= i64(n)
	}
	// the nodes now run its lookahead ahead of the output
	if lane == 0 {
		e.cursor, e.ahead = to, e.no_master ? 0 : i64(e.master.latency)
		e.master.stats = {}
	}
}

// Starts node `k` at the cursor: a track's notes chased there, a node's
// effects and its inputs' delay lines reset to its time.
@(private = "file")
node_start :: proc(e: ^Engine, w: ^Worker, k: int) {
	s := e.song
	nd := &e.nodes[k]
	nd.started = true
	slice.zero(e.dirty[RING * CHUNK_BLOCKS * k:][:RING * CHUNK_BLOCKS])
	NODE_RUNS[s.nodes[k].kind].start(e, w, k, e.cursor + nd.lead)
	for i in nd.inputs.first ..< base.span_end(nd.inputs) {
		x := &e.edges[i]
		slice.zero(e.rings[x.ring.first:base.span_end(x.ring)])
		x.pos = e.cursor + e.nodes[s.edges[i].from].lead
		x.sound = min(i64) / 2
	}
}

// Where a walk hands each chunk as it is made: into the mix (and the stems,
// when given) from the walk's first sample, or, with a sink, to it in order
// (the mix as the master made it, the stems through `scratch`: a chunk each);
// with neither, nowhere (a seek's walk).
Walk_Out :: struct {
	l, r:    []f32,
	stems:   [][2][]f32,
	sink:    Sink,
	at:      i64, // the sink's `at` of the walk's first sample
	scratch: [][2][]f32,
}

// The song's next `n` samples, in chunks: every started node makes each, a
// chunk once what feeds it has (a track its voices and chain, a bus its
// inputs and chain), the master's last (mastered unless `no_master`;
// `master` false: only the nodes before it, a seek's walk), each chunk handed
// to `out` as the last node makes it. Lane code: lane 0 sets the walk up
// (its `n`, `master` and `out` are the ones read), then a loop a lane, on as
// many lanes as nodes can run at once, each with its worker; lane 0 moves
// the cursor and every lane goes on from there. A stop (work.stopped) ends
// it before its next node: `out` has had the chunks before it, the cursor
// moves on as if it hadn't stopped, and the engine is marked to seek there.
@(private = "file")
walk :: proc(e: ^Engine, n: int, master: bool, out: Walk_Out) -> (cut: bool) {
	lane, lanes := work.lane_here()
	f := &e.flow
	loops := min(lanes, len(e.nodes))
	if lane == 0 {
		edits_apply(e)
		chunks := (n + CHUNK - 1) / CHUNK
		f.chunks, f.frames, f.master, f.out, f.stop = chunks, n, master, out, false
		if loops == 1 {
			w := e.workers[0]
			context.temp_allocator = virtual.arena_allocator(&w.temp)
			for c in 0 ..< chunks {
				if work.stopped() {
					f.stop = true
					break
				}
				flow_chunk(e, w, c)
				for k in e.order {
					node_chunk(e, w, int(k))
					temp_reset(w)
				}
				take(e, c)
				buffers_give(e, c % RING)
			}
		} else {
			workers_fit(e, loops)
			f.taken, f.taking, f.head, f.tail = 0, 0, 0, 0
			for c in 0 ..< RING {
				f.left[c] = c < chunks ? i32(len(e.nodes)) : 0
			}
			slice.zero(f.made)
			slice.zero(f.queued)
			for k in e.order {
				flow_try(e, int(k))
			}
		}
	}
	if loops > 1 {
		work.lane_sync() // the walk is set up
		if lane < loops {
			flow_loop(e, e.workers[lane])
		}
	}
	work.lane_sync() // its every chunk handed on, or a stop seen
	// whether it stopped, every lane's: read before lane 0 moves on (the
	// engine may be gone once it leaves)
	cut = sync.atomic_load(&f.stop)
	if lane == 0 {
		if cut {
			// the chunks made and never taken give their buffers back
			for slot in 0 ..< RING {
				buffers_give(e, slot)
			}
			e.stopped = true
		}
		f.out = {}
		e.cursor += i64(f.frames)
	}
	work.lane_sync() // the cursor where lane 0 left it, for every lane
	return
}

// Chunk c of the walk to its out: the master's, and each stem's at its
// placement's level (silence where it made none), where the mix is: what
// its node made `ahead + lead` before this chunk, then this chunk's. Every
// walk's chunks leave their last samples in the stems' tails, a seek's too,
// so a stream's first stem samples are the ones its nodes made before it.
@(private = "file")
take :: proc(e: ^Engine, c: int) {
	out := &e.flow.out
	slot := c % RING
	at := c * CHUNK
	n := min(CHUNK, e.flow.frames - at)
	first := len(e.song.tracks)
	size := e.stem_size
	stems := out.stems
	o := at
	if out.sink.take != nil {
		stems, o = out.scratch, 0
	}
	ml, mr: []f32
	if out.l != nil || out.sink.take != nil {
		ml, mr = chunk_of(e, slot, int(song.master_node(e.song)), n)
		if out.sink.take == nil {
			copy(out.l[at:], ml)
			copy(out.r[at:], mr)
		}
	}
	for p in 0 ..< stem_count(e.song) {
		k := first + p
		tail := e.stem_tail[2 * size * i64(p):][:2 * size]
		dirty := e.dirty[(k * RING + slot) * CHUNK_BLOCKS:][:CHUNK_BLOCKS]
		lead := int(e.ahead + e.nodes[k].lead) // how far this chunk runs ahead of the mix
		from := e.cursor + i64(at) // the mix's song sample at the chunk's start
		// sample i of the chunk: 0 when its block made none
		sample :: #force_inline proc(e: ^Engine, slot, k: int, dirty: []bool, i, n: int) -> (f32, f32) {
			j := i / BLOCK
			if !dirty[j] {
				return 0, 0
			}
			l, r := slot_block(e, slot, k, j, min(BLOCK, n - j * BLOCK))
			return l[i % BLOCK], r[i % BLOCK]
		}
		if p < len(stems) {
			st := stems[p]
			g := e.stem_gain[p]
			// the first `lead` from the tail, the rest from this chunk
			held := min(lead, n)
			for i in 0 ..< held {
				x := (from + i64(i)) & (size - 1)
				st[0][o + i] = tail[x] * g
				st[1][o + i] = tail[size + x] * g
			}
			for j := 0; j * BLOCK < n - held; j += 1 {
				m := min(BLOCK, n - held - j * BLOCK)
				b := o + held + j * BLOCK
				if dirty[j] {
					sl, sr := slot_block(e, slot, k, j, m)
					for i in 0 ..< m {
						st[0][b + i] = sl[i] * g
						st[1][b + i] = sr[i] * g
					}
				} else {
					slice.zero(st[0][b:][:m])
					slice.zero(st[1][b:][:m])
				}
			}
		}
		// this chunk's last samples (the node's song samples from + lead on)
		// for the next chunk's first
		keep := min(int(size), n)
		for i in n - keep ..< n {
			x := (from + i64(lead) + i64(i)) & (size - 1)
			tail[x], tail[size + x] = sample(e, slot, k, dirty, i, n)
		}
	}
	if out.sink.take != nil {
		views := make([][2][]f32, len(stems), context.temp_allocator)
		for st, p in stems {
			views[p] = {st[0][:n], st[1][:n]}
		}
		out.sink.take(out.sink.data, out.at + i64(at), ml, mr, views)
	}
}

node_chunk :: proc(e: ^Engine, w: ^Worker, k: int) {
	nd := &e.nodes[k]
	kind := e.song.nodes[k].kind
	n := w.frames
	dirty := e.dirty[(k * RING + w.slot) * CHUNK_BLOCKS:][:CHUNK_BLOCKS]
	if !nd.started {
		slice.zero(dirty)
		return
	}
	if kind == .Master && !w.master {
		return
	}
	if !node_may_write(e, w, k) {
		slice.zero(dirty)
		switch {
		case kind == .Track && e.mix.tracks[k].muted:
			track_skip(e, w, k, n)
		case kind == .Track:
			e.tracks[k].cursor += i64(n)
		case kind == .Voices:
			e.groups[e.song.nodes[k].ref].cursor += i64(n)
		case:
			for j := 0; j * BLOCK < n; j += 1 {
				node_inputs(e, w, k, j, nil, nil) // its delay lines' rings, silence written
			}
		}
		return
	}
	buffer_take(e, w, k)
	for j := 0; j * BLOCK < n; j += 1 {
		m := min(BLOCK, n - j * BLOCK)
		l, r := node_block(e, w, k, j, m)
		w.key_l, w.key_r = node_keys(e, w, k, j, m)
		dirty[j] = NODE_RUNS[kind].block(e, w, k, j, l, r)
	}
}

// Whether node k may write in the worker's chunk: the master always; a
// track's strip (not muted) while it is awake or a note of its starts in
// it; a voice group while a voice sounds, its tails are awake, or a note of
// its starts in it; a summing node while a source has sound in it, a delay
// line may read sound, or its chain is awake.
@(private = "file")
node_may_write :: proc(e: ^Engine, w: ^Worker, k: int) -> bool {
	s := e.song
	nd := &e.nodes[k]
	n := i64(w.frames)
	switch s.nodes[k].kind {
	case .Master:
		return true
	case .Track:
		if e.mix.tracks[k].muted {
			return false
		}
		run := &e.tracks[k]
		input := run.cursor + nd.latency
		end := base.span_end(s.tracks[k].notes)
		return input < nd.awake_until || (run.next_note < end && base.samples_from_seconds(s.notes.time[run.next_note]) < input + n)
	case .Voices:
		gi := int(s.nodes[k].ref)
		run := &e.groups[gi]
		input := run.cursor + nd.latency
		if input < nd.awake_until || group_sounding(e, gi) {
			return true
		}
		end := base.span_end(s.tracks[s.groups[gi].track].notes)
		return run.next_note < end && base.samples_from_seconds(s.notes.time[run.next_note]) < input + n
	case .Part, .Return, .Bus, .Song:
		if nd.chain.count > 0 && w.at + nd.lead + nd.latency < nd.awake_until {
			return true
		}
		for i in nd.inputs.first ..< base.span_end(nd.inputs) {
			x := s.edges[i]
			run := &e.edges[i]
			if x.kind != .Audio || run.looped {
				continue
			}
			for j := 0; j * BLOCK < int(n); j += 1 {
				if dirty_at(e, w, int(x.from), j) {
					return true
				}
			}
			if run.delay > 0 && run.pos - run.delay <= run.sound {
				return true
			}
		}
	}
	return false
}

// How each kind of node runs: put at song sample `at` (its output's: a
// seek's start), and over its next block, whether it holds sound.
// A block is the j-th of the chunk (its song sample: block_at).
Node_Run_Row :: struct {
	start: proc(e: ^Engine, w: ^Worker, k: int, at: i64),
	block: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> bool,
}

NODE_RUNS := [song.Node_Kind]Node_Run_Row {
	.Track  = {track_node_start, track_node_block},
	.Voices = {group_node_start, group_node_block},
	.Part   = {sum_start, sum_block},
	.Return = {sum_start, sum_block},
	.Bus    = {sum_start, sum_block},
	.Song   = {sum_start, song_block},
	.Master = {sum_start, master_node_block},
}

// A track's strip: its notes' tails to `at` (its groups' started notes'
// ends), its chain reset there; a block of its groups' voices through its
// strip (muted: played unheard).
@(private = "file")
track_node_start :: proc(e: ^Engine, w: ^Worker, k: int, at: i64) {
	track_seek(e, w, k, at)
}

@(private = "file")
track_node_block :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> bool {
	if e.mix.tracks[k].muted {
		discard := w.scratch[4 * BLOCK:][:2 * BLOCK]
		track_block(e, w, k, j, discard[:len(l)], discard[BLOCK:][:len(l)])
		return false
	}
	return track_block(e, w, k, j, l, r)
}

// A voice group: its notes chased to `at`; a block of its voices.
@(private = "file")
group_node_start :: proc(e: ^Engine, w: ^Worker, k: int, at: i64) {
	group_seek(e, w, int(e.song.nodes[k].ref), at)
}

@(private = "file")
group_node_block :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> bool {
	return group_block(e, w, int(e.song.nodes[k].ref), l, r)
}

// A node summing its inputs (a part, a return, a bus): its chain reset to
// its input's time, asleep until sound comes; a block of its inputs through
// its chain.
@(private = "file")
sum_start :: proc(e: ^Engine, w: ^Worker, k: int, at: i64) {
	nd := &e.nodes[k]
	for f in e.fx[nd.chain.first:base.span_end(nd.chain)] {
		reset_fx(e, k, f, at + nd.latency)
	}
	nd.awake_until = at + nd.latency
}

@(private = "file")
sum_block :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> bool {
	heard := node_inputs(e, w, k, j, l, r)
	return e.nodes[k].chain.count > 0 ? node_chain_run(e, w, k, j, l, r, heard) : heard
}

// A placement's: what its song plays, at its level, ducked, windowed.
@(private = "file")
song_block :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> bool {
	heard := node_inputs(e, w, k, j, l, r)
	if heard {
		placement_block(e, w, k, j, l, r)
	}
	return heard
}

// The master: the mix through its Master_Run (unless its host runs the
// master itself: no_master).
@(private = "file")
master_node_block :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> bool {
	if !node_inputs(e, w, k, j, l, r) {
		slice.zero(l)
		slice.zero(r)
	}
	if !e.no_master && master_run_active(&e.master) {
		master_run_block(&e.master, l, r)
	}
	return true
}

// Block j of node k's chunk in ring slot `slot`, n samples of it (its
// buffer's: it holds one where it wrote).
@(private = "file")
slot_block :: #force_inline proc(e: ^Engine, slot, k, j, n: int) -> ([]f32, []f32) {
	b := int(e.buffer_of[k * RING + slot])
	buf := e.buffers.slabs[b / BUFFER_SLAB][(b % BUFFER_SLAB) * 2 * CHUNK:][:2 * CHUNK]
	return buf[j * BLOCK:][:n], buf[CHUNK + j * BLOCK:][:n]
}

// Block j of node k's chunk, the one the worker runs.
@(private = "file")
node_block :: #force_inline proc(e: ^Engine, w: ^Worker, k, j, n: int) -> ([]f32, []f32) {
	return slot_block(e, w.slot, k, j, n)
}

// Node k's chunk in ring slot `slot`, its first n samples.
@(private = "file")
chunk_of :: #force_inline proc(e: ^Engine, slot, k, n: int) -> ([]f32, []f32) {
	return slot_block(e, slot, k, 0, n)
}

// The song sample block j of the worker's chunk starts at.
@(private = "file")
block_at :: #force_inline proc(w: ^Worker, j: int) -> i64 {
	return w.at + i64(j * BLOCK)
}

@(private = "file")
dirty_at :: #force_inline proc(e: ^Engine, w: ^Worker, k, j: int) -> bool {
	return e.dirty[(k * RING + w.slot) * CHUNK_BLOCKS + j]
}

// A bus's or a return's chain over its block (its input summed in place):
// awake stretches run it, from the first sound after a silence (its effects
// reset there) to its tail after the last; asleep, the block stays silent.
// Whether it put out anything.
@(private = "file")
node_chain_run :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32, heard: bool) -> (wrote: bool) {
	nd := &e.nodes[k]
	n := len(l)
	start := block_at(w, j) + nd.lead + nd.latency // its input's song sample at l[0]
	if !heard && start >= nd.awake_until {
		return false // asleep, nothing coming: its block untouched
	}
	if !heard {
		// awake, its tail over silence
		slice.zero(l)
		slice.zero(r)
	}
	sound :: #force_inline proc(l, r: []f32, j: int) -> bool {return l[j] != 0 || r[j] != 0}
	for i := 0; i < n; {
		if start + i64(i) >= nd.awake_until {
			// asleep: silent to the next sound, where it wakes fresh
			x := i
			for x < n && !sound(l, r, x) {
				x += 1
			}
			if x == n {
				break
			}
			for f in e.fx[nd.chain.first:base.span_end(nd.chain)] {
				reset_fx(e, k, f, start + i64(x))
			}
			nd.awake_until = start + i64(x) + 1 + nd.tail
			i = x
		}
		// awake: on until the input has been silent for its tail
		x := i
		for x < n && start + i64(x) < nd.awake_until {
			if sound(l, r, x) {
				nd.awake_until = start + i64(x) + 1 + nd.tail
			}
			x += 1
		}
		kl, kr := w.key_l, w.key_r
		if kl != nil {
			kl, kr = kl[i:x], kr[i:x]
		}
		w.fx_scratch.tempo = node_tempo(e, k)
		run_fx(e, w, nd.chain, start + i64(i), l[i:x], r[i:x], kl, kr)
		wrote = true
		i = x
	}
	return
}

// What a node's effects' sidechains hear: its key edges' sources summed
// (nil: it has none, so they hear the node itself).
@(private = "file")
node_keys :: proc(e: ^Engine, w: ^Worker, k, j, n: int) -> ([]f32, []f32) {
	s := e.song
	kl, kr := w.keys[:n], w.keys[BLOCK:][:n]
	found := false
	inputs := e.nodes[k].inputs
	for i in inputs.first ..< base.span_end(inputs) {
		x := s.edges[i]
		if x.kind != .Key || e.edges[i].looped {
			continue
		}
		if !found {
			slice.zero(kl)
			slice.zero(kr)
			found = true
		}
		if !dirty_at(e, w, int(x.from), j) {
			continue
		}
		sl, sr := node_block(e, w, int(x.from), j, n)
		g := f32(e.mix.edges[i].to)
		add_scaled(kl, sl, nil, g)
		add_scaled(kr, sr, nil, g)
	}
	if !found {
		return nil, nil
	}
	return kl, kr
}

// A node's input: its edges' sources summed in edge order, each at its gain
// (through its delay line where it has one). Whether any sound came in: only
// then is its block written (cleared by the first source that sounds), so a
// silent node touches nothing.
@(private = "file")
node_inputs :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) -> (heard: bool) {
	s := e.song
	n := min(BLOCK, w.frames - j * BLOCK)
	first :: #force_inline proc(heard: ^bool, l, r: []f32) {
		if !heard^ {
			slice.zero(l)
			slice.zero(r)
			heard^ = true
		}
	}
	inputs := e.nodes[k].inputs
	for i in inputs.first ..< base.span_end(inputs) {
		x := s.edges[i]
		run := &e.edges[i]
		if x.kind != .Audio || run.looped {
			continue
		}
		// a send a lane or an edit moves: its level per sample, at this node's input time
		gains: []f32
		edge_at := block_at(w, j) + e.nodes[k].lead + e.nodes[k].latency
		level := e.mix.edges[i]
		gain := f32(level.to)
		if lanes := lane_rows(e, e.lanes.edges[i]); len(lanes) > 0 {
			gains = lane_gains(e, w, lanes[0], {}, edge_at, n)
		} else if level_moving(level, edge_at, n) {
			gains = lane_gains(e, w, -1, level, edge_at, n)
		}
		sounds := dirty_at(e, w, int(x.from), j)
		sl, sr: []f32
		if sounds {
			sl, sr = node_block(e, w, int(x.from), j, n)
		}
		if run.delay > 0 {
			// written at the source's time, read `delay` behind it
			size := i64(run.ring.count / 2)
			mask := size - 1
			rl := e.rings[run.ring.first:][:size]
			rr := e.rings[i64(run.ring.first) + size:][:size]
			if sounds {
				run.sound = run.pos + i64(n) - 1
			}
			// the ring is written whatever comes (what it holds is its
			// source's past), read only while what it reads may hold sound (a
			// ring at least delay + BLOCK long: no write here reaches a read)
			for i in 0 ..< n {
				t := run.pos + i64(i)
				rl[t & mask] = sounds ? sl[i] : 0
				rr[t & mask] = sounds ? sr[i] : 0
			}
			if run.pos - run.delay <= run.sound {
				first(&heard, l, r)
				for i in 0 ..< n {
					t := run.pos + i64(i) - run.delay
					g := gains != nil ? gains[i] : gain
					l[i] += rl[t & mask] * g
					r[i] += rr[t & mask] * g
				}
			}
			run.pos += i64(n)
			continue
		}
		if !sounds {
			continue
		}
		first(&heard, l, r)
		add_scaled(l[:n], sl, gains, gain)
		add_scaled(r[:n], sr, gains, gain)
	}
	return
}

// out += x scaled by gains, a gain a sample (nil: by gain): an edge's sum
// into what it feeds, its sound or its key. Three buffers that never
// overlap (another node's block, this node's input, the worker's gains).
@(private = "file")
add_scaled :: proc "contextless" (#no_alias out, x, gains: []f32, gain: f32) #no_bounds_check {
	n := len(out)
	from := x[:n]
	if gains != nil {
		by := gains[:n]
		for i in 0 ..< n {
			out[i] += from[i] * by[i]
		}
		return
	}
	for i in 0 ..< n {
		out[i] += from[i] * gain
	}
}

// A placement's node over a block of what its song plays: its level, its
// duck under the voice, its window (`at`: the song sample of l[0]).
@(private = "file")
placement_block :: proc(e: ^Engine, w: ^Worker, k: int, j: int, l, r: []f32) {
	s := e.song
	pl := s.placements[s.nodes[k].ref]
	at := block_at(w, j) + e.nodes[k].lead
	if lanes := lane_rows(e, e.lanes.placements[s.nodes[k].ref]); len(lanes) > 0 {
		// its level moving (a song's `master/gain_db`), from where it is placed
		g := lane_gains(e, w, lanes[0], {}, at, len(l))
		for i in 0 ..< len(l) {
			l[i] *= g[i]
			r[i] *= g[i]
		}
	}
	if level := e.mix.placements[s.nodes[k].ref]; level_moving(level, at, len(l)) {
		g := lane_gains(e, w, -1, level, at, len(l))
		for i in 0 ..< len(l) {
			l[i] *= g[i]
			r[i] *= g[i]
		}
	} else if g := f32(level.to); g != 1 {
		for i in 0 ..< len(l) {
			l[i] *= g
			r[i] *= g
		}
	}
	if row := SIDECHAIN_TABLE[pl.duck.mode]; row.duck != nil {
		row.duck(s, pl.duck, at, l, r)
	}
	if pl.window.stop > pl.window.start {
		apply_window(pl.window, e.nodes[k].origin, at, l, r)
	}
}

// A track's strip put at `at` (its output's): its chain reset at its
// input's time, awake as long as the notes its groups chased there sound
// (their ends, the groups started first).
@(private = "file")
track_seek :: proc(e: ^Engine, w: ^Worker, ti: int, at: i64) {
	s := e.song
	t := s.tracks[ti]
	run := &e.tracks[ti]
	run.cursor = at
	nd := &e.nodes[ti]
	input := at + nd.latency
	nd.awake_until = input // dormant unless a note is still sounding
	reset_track_fx(e, w, ti, input)
	first, count := int(t.notes.first), int(t.notes.count)
	k := first_note_from(s, first, count, input)
	run.next_note = i32(first + k)
	for i in first ..< first + k {
		if e.note_end[i] != min(i64) {
			nd.awake_until = max(nd.awake_until, e.note_end[i] + nd.tail)
		}
	}
}

// The first of a track's notes (from `first`, `count` of them) starting at
// or after song sample `at`: its offset.
@(private = "file")
first_note_from :: proc(s: ^song.Song, first, count: int, at: i64) -> int {
	k, _ := slice.binary_search_by(s.notes.time[first:first + count], base.seconds_from_samples(at), proc(x, target: base.Seconds) -> slice.Ordering {
		return x < target - 0.5 / RATE ? .Less : .Greater
	})
	return k
}

// The next of group gi's notes from note i (its track's end: none).
@(private = "file")
group_next :: proc(s: ^song.Song, gi: int, i: i32) -> i32 {
	g := s.groups[gi]
	t := s.tracks[g.track]
	end := base.span_end(t.notes)
	i := i
	for i < end && !song.note_in_group(t, i, g) {
		i += 1
	}
	return i
}

// A voice group put at `at` (its track's input's time): every voice of its
// notes sounding there started and played up to it (chased); where each
// ends, for its track's strip (the notes it skips: not started).
@(private = "file")
group_seek :: proc(e: ^Engine, w: ^Worker, gi: int, at: i64) {
	s := e.song
	g := s.groups[gi]
	ti := int(g.track)
	t := s.tracks[ti]
	run := &e.groups[gi]
	run.cursor = at
	nd := &e.nodes[e.groups_at + gi]
	input := at + nd.latency
	nd.awake_until = input // dormant unless a note is still sounding
	for k in run.slots.first ..< base.span_end(run.slots) {
		e.slot_note[k] = -1
		e.slot_choke[k] = 0
		e.slot_cut_at[k] = max(i64)
	}
	first, count := int(t.notes.first), int(t.notes.count)
	k := first_note_from(s, first, count, input)
	run.next_note = group_next(s, gi, i32(first + k))
	// chase what is still sounding: earlier notes whose tails reach `input`
	p := s.params[t.instrument]
	mono := device.voice_mono(&p, &e.env)
	// a voice that remembers earlier notes (a mono program's slew) replays
	// those within its memory, from a fresh state, as it would have played them
	memory := i64(math.ceil(device.voice_memory(&p, &e.env) * RATE))
	// in time order: every voice sounding played up to the next note's start,
	// then that note started (so what it cuts or slides into is cut or slid
	// into where it was), then all of them up to `input`
	jump := device.voice_jump(&p, &e.env)
	// a mono voice's notes slide into one another, what it plays carrying on
	// (its oscillators' phase, its envelopes): a chain of notes each still
	// sounding (or within its memory) when the next starts is replayed from
	// its first, which started fresh
	from := first
	if mono {
		from = first + k
		reach := input
		for i := first + k - 1; i >= first; i -= 1 {
			if !song.note_in_group(t, i32(i), g) {
				continue
			}
			n := note_from_row(s, i)
			start := base.samples_from_seconds(n.time)
			tail := i64(math.ceil(f64(device.note_tail(&p, n, &e.env)) * RATE))
			if reach - start >= tail && reach - start > memory {
				break
			}
			from, reach = i, min(reach, start)
		}
	}
	for i := first; i < first + k; i += 1 {
		if !song.note_in_group(t, i32(i), g) {
			continue
		}
		e.note_end[i] = min(i64)
		n := note_from_row(s, i)
		start := base.samples_from_seconds(n.time)
		if mono {
			if i >= from {
				chase_to(e, w, gi, start, jump)
				start_note(e, w, gi, i32(i), mono, start)
			}
			continue
		}
		tail := i64(math.ceil(f64(device.note_tail(&p, n, &e.env)) * RATE))
		over := input - start >= tail && input - start > memory
		if over && !group_sounding(e, gi) {
			continue
		}
		chase_to(e, w, gi, start, jump)
		if over {
			// its sound is over by `input`, what it cut is still cut
			note_cuts(e, gi, i32(i), n)
			continue
		}
		start_note(e, w, gi, i32(i), mono, start)
	}
	chase_to(e, w, gi, input, jump)
}

@(private = "file")
group_sounding :: proc(e: ^Engine, gi: int) -> bool {
	run := &e.groups[gi]
	for k in run.slots.first ..< base.span_end(run.slots) {
		if e.slot_note[k] >= 0 {
			return true
		}
	}
	return false
}

// What a note does to the voices sounding when it starts, without
// sounding itself (a seek passing a note that is over by where it lands):
// its layers' off_by cuts and polyphony (a pad's chokes are each voice's
// own: choke_at).
@(private = "file")
note_cuts :: proc(e: ^Engine, gi: int, ni: i32, n: device.Note) {
	run := &e.groups[gi]
	t := e.song.tracks[e.song.groups[gi].track]
	p := e.song.params[t.instrument]
	program := i32(p[.Program])
	if program < 0 || n.kind == .Keyswitch || e.programs.programs[program].layer_mode != .All {
		return
	}
	layers: [device.MAX_LAYERS]i32
	rand := f32(base.hash_unit(e.song.notes.seed[ni] ~ 0x5ead))
	for l in layers[:device.graph_layers(&e.programs, program, n, rand, layers[:])] {
		layer_cuts(e, run, ni, l, n)
	}
}

// Every voice of group gi sounding played up to song sample `at` (a seek's
// chase; a voice that jumps is put there), each cut where its choke falls
// on the way.
@(private = "file")
chase_to :: proc(e: ^Engine, w: ^Worker, gi: int, at: i64, jump: bool) {
	s := e.song
	run := &e.groups[gi]
	ti := int(s.groups[gi].track)
	discard := w.scratch[4 * BLOCK:][:2 * BLOCK]
	stepped := track_has_controls(e, ti)
	defer run.lane_cell = -1 // set again where it plays on
	for k in run.slots.first ..< base.span_end(run.slots) {
		slot := int(k)
		if e.slot_note[slot] < 0 {
			continue
		}
		started := base.samples_from_seconds(s.notes.time[e.slot_note[slot]])
		target := at - started
		if jump {
			if e.slot_at[slot] == 0 {
				play_slot(e, w, ti, slot, discard[:0], discard[BLOCK:][:0]) // its state set from the note
			}
			e.slot_at[slot] = max(e.slot_at[slot], target)
			continue
		}
		for e.slot_note[slot] >= 0 && e.slot_at[slot] < target {
			t := started + e.slot_at[slot]
			if e.slot_cut_at[slot] <= t {
				slot_cut(e, slot, device.CHOKE_SAMPLES)
				e.slot_cut_at[slot] = max(i64)
			}
			m := int(min(target - e.slot_at[slot], BLOCK, e.slot_cut_at[slot] - t))
			if stepped {
				run.lane_cell = -1
				track_lanes_apply(e, gi, t)
				m = cell_piece(t, m, true)
			}
			slice.zero(discard[:2 * BLOCK])
			if !play_slot(e, w, ti, slot, discard[:m], discard[BLOCK:][:m]) {
				break
			}
		}
		if e.slot_note[slot] >= 0 && e.slot_cut_at[slot] <= at {
			slot_cut(e, slot, device.CHOKE_SAMPLES)
			e.slot_cut_at[slot] = max(i64)
		}
	}
}

// An effect put at song sample `at` of node k's chain: at its own song's
// sample (the node's origin off), so a placed song's reverb wobbles and its
// LFOs swing as they do alone.
@(private = "file")
reset_fx :: proc(e: ^Engine, k: int, f: Fx_Run, at: i64) {
	p := e.mix.params[f.device]
	state := e.fx_bytes[f.state.first:base.span_end(f.state)]
	device.effect_reset(e.song.devices[f.device], state, &p, at - e.nodes[k].origin)
}

// After a stop cut a walk short, the engine seeks (exact) at its cursor
// before it renders again. Lane code: lane 0's word for it, every lane's.
@(private = "file")
engine_resume :: proc(e: ^Engine) {
	lane, _ := work.lane_here()
	again := lane == 0 && e.stopped
	work.lane_broadcast(&again)
	if again {
		engine_seek(e, e.cursor, true)
	}
}

// Streams the next len(l) samples of the mix into l and r (and into stems,
// when given: one [2][]f32 per stem (stem_count: the parts, then the
// returns, then the buses), as long as l, what goes into the master),
// returning to the caller with them filled: for a preview playing, or a
// frame. Lane code: the nodes run on the caller's lanes (one, on a thread
// that is no lane), into lane 0's l, r and stems. After a stop, it seeks
// (exact) where it was first.
engine_process :: proc(e: ^Engine, l, r: []f32, stems: [][2][]f32 = nil) {
	engine_resume(e)
	walk(e, len(l), true, {l = l, r = r, stems = stems})
}

// The next `frames` samples handed to `sink` a chunk at a time, in order (its
// `at` counted from where they start), with each stem when `stems`: an
// export's. The sink is called on whichever lane makes the chunk, one call
// at a time. Lane code: lane 0's `frames`, `sink` and `stems`. After a stop,
// it seeks (exact) where it was first.
engine_stream :: proc(e: ^Engine, frames: int, sink: Sink, stems: bool) {
	engine_resume(e)
	lane, _ := work.lane_here()
	heap := runtime.heap_allocator()
	slab: []f32
	scratch: [][2][]f32
	if lane == 0 {
		parts := stems ? stem_count(e.song) : 0
		slab = make([]f32, 2 * CHUNK * parts, heap)
		scratch = make([][2][]f32, parts, heap)
		for p in 0 ..< parts {
			scratch[p] = {slab[2 * CHUNK * p:][:CHUNK], slab[2 * CHUNK * p + CHUNK:][:CHUNK]}
		}
	}
	walk(e, frames, true, {sink = sink, scratch = scratch})
	delete(slab, heap)
	delete(scratch, heap)
}

// Stem `p`'s name, for a file: a part's own ("drums"), a return's or a
// bus's with its kind ("return-hall", "bus-glue").
stem_name :: proc(s: ^song.Song, p: int, allocator := context.temp_allocator) -> string {
	switch {
	case p < len(s.parts):
		return s.parts[p]
	case p < len(s.parts) + len(s.returns):
		return strings.concatenate({"return-", s.returns[p - len(s.parts)].name}, allocator)
	}
	return strings.concatenate({"bus-", s.buses[p - len(s.parts) - len(s.returns)].name}, allocator)
}

// The stems an export gives: the parts first, so part p is stem p, then the
// returns, then the buses (each at its placement's level).
stem_count :: proc(s: ^song.Song) -> int {
	return len(s.parts) + len(s.returns) + len(s.buses)
}

// A muted track's strip over a chunk of n samples: played unheard (its
// chain and its awake hours as if heard).
@(private = "file")
track_skip :: proc(e: ^Engine, w: ^Worker, ti: int, n: int) {
	discard := w.scratch[4 * BLOCK:][:2 * BLOCK]
	for j := 0; j * BLOCK < n; j += 1 {
		m := min(n - j * BLOCK, BLOCK)
		track_block(e, w, ti, j, discard[:m], discard[BLOCK:][:m])
	}
}

// A slot's state, as its voice sees it (it uses only its own bytes of it).
@(private = "file")
slot_state :: #force_inline proc(e: ^Engine, slot: int) -> ^device.Voice_State {
	return (^device.Voice_State)(&e.voices[e.slot_at_byte[slot]])
}

// A slot of group gi for note `ni`: the mono device's one (its state kept:
// the voice tells a slide from a new attack), else a free one (zeroed),
// else the oldest (counted as stolen). Where its sound ends is kept for its
// track's strip, and where a later note's pad chokes it, for its voice.
@(private = "file")
start_note :: proc(e: ^Engine, w: ^Worker, gi: int, ni: i32, mono: bool, start: i64) -> []int {
	run := &e.groups[gi]
	ti := int(e.song.groups[gi].track)
	t := e.song.tracks[ti]
	p := e.song.params[t.instrument]
	p[.Program] = f32(run.program) // its group's (a copy where a lane moves it)
	n := note_from_row(e.song, int(ni))
	if n.kind == .Keyswitch {
		return nil // it switches the regions later notes play; it doesn't sound
	}
	tail := i64(math.ceil(f64(device.note_tail(&p, n, &e.env)) * RATE))
	nd := &e.nodes[e.groups_at + gi]
	nd.awake_until = max(nd.awake_until, start + tail + nd.tail)
	e.note_end[ni] = start + tail
	// a layered program's note: a voice per layer it starts (its regions)
	program := i32(p[.Program])
	layers: [device.MAX_LAYERS]i32
	count := 1
	layered := program >= 0 && e.programs.programs[program].layer_mode == .All
	if layered {
		rand := f32(base.hash_unit(e.song.notes.seed[ni] ~ 0x5ead))
		count = device.graph_layers(&e.programs, program, n, rand, layers[:])
	}
	slots := make([]int, count, context.temp_allocator)
	for li in 0 ..< count {
		layer := layered ? layers[li] : -1
		slot := slot_free(e, run, mono)
		if layered {
			layer_cuts(e, run, ni, layer, n)
		}
		// a mono voice still sounding keeps what it holds into the next note (a
		// slide, a slew's charge); one that has fallen silent, or any other,
		// starts from nothing
		fresh := !mono || e.slot_note[slot] < 0
		if fresh {
			mem.zero(&e.voices[e.slot_at_byte[slot]], device.voice_bytes(&p, &e.env))
		}
		e.slot_note[slot] = ni
		e.slot_at[slot] = 0
		e.slot_choke[slot] = 0
		e.slot_cut_at[slot] = max(i64)
		if _, ok := device.graph_start(slot_state(e, slot), &p, n, &e.env, fresh, layer); !ok {
			e.slot_note[slot] = -1
		} else if !layered {
			e.slot_cut_at[slot] = choke_at(e, ti, program, ni, start, device.graph_total(slot_state(e, slot)))
		}
		slots[li] = slot
	}
	return slots
}

// The song sample a later note of track ti cuts note ni's voice at (its pad
// one that note's pad chokes, starting while the voice still sounds: its
// `total` samples from `start`); max: none. The note table decides it, so a
// voice knows it whichever group plays the note that chokes it.
@(private = "file")
choke_at :: proc(e: ^Engine, ti: int, program: i32, ni: i32, start: i64, total: i64) -> i64 {
	s := e.song
	pad := s.notes.pad[ni]
	if pad == 0 {
		return max(i64)
	}
	for j := ni + 1; j < base.span_end(s.tracks[ti].notes); j += 1 {
		at := base.samples_from_seconds(s.notes.time[j])
		if at - start >= total {
			break
		}
		n := note_from_row(s, int(j))
		if n.kind != .Keyswitch && slice.contains(device.graph_chokes(&e.programs, program, n), pad) {
			return at
		}
	}
	return max(i64)
}

// A slot for a new voice: a free one, else the one playing longest (a
// stolen note: a finding); a mono track's one.
@(private = "file")
slot_free :: proc(e: ^Engine, run: ^Group_Run, mono: bool) -> int {
	first := int(run.slots.first)
	if mono {
		return first
	}
	oldest := first
	for k in first ..< int(base.span_end(run.slots)) {
		if e.slot_note[k] < 0 {
			return k
		}
		if e.slot_at[k] > e.slot_at[oldest] {
			oldest = k
		}
	}
	run.stolen += 1
	return oldest
}

// Fades slot k out over `samples` (a choke, an off_by cut).
@(private = "file")
slot_cut :: proc(e: ^Engine, k: int, samples: i32) {
	if e.slot_choke[k] != 0 {
		return
	}
	e.slot_choke[k] = max(samples, 1)
	e.slot_choke_len[k] = max(samples, 1)
}

// What starting a voice of `layer` does to the track's other voices (not
// its own note's): those whose off_by is its group stop by their off_mode;
// past its group's polyphony, or note_polyphony on its key, the oldest of
// them stops.
@(private = "file")
layer_cuts :: proc(e: ^Engine, run: ^Group_Run, ni: i32, layer: i32, n: device.Note) {
	progs := &e.programs
	l := progs.regions[progs.layers[layer].row]
	group_count, key_count := 0, 0
	oldest_group, oldest_key := -1, -1
	key := math.round(f32(n.pitch))
	for k in run.slots.first ..< base.span_end(run.slots) {
		if e.slot_note[k] < 0 || e.slot_note[k] == ni || e.slot_choke[k] != 0 {
			continue
		}
		other := device.graph_layer(slot_state(e, int(k)))
		if other < 0 {
			continue
		}
		o := progs.regions[progs.layers[other].row]
		if o.off_by != 0 && o.off_by == l.group {
			switch o.off_mode {
			case .Fast:
				slot_cut(e, int(k), device.CHOKE_SAMPLES)
			case .Normal:
				device.graph_release_now(slot_state(e, int(k)))
			case .Time:
				slot_cut(e, int(k), i32(max(o.off_time, 0) * RATE))
			}
			continue
		}
		if o.group != l.group {
			continue
		}
		group_count += 1
		if oldest_group < 0 || e.slot_at[k] > e.slot_at[oldest_group] {
			oldest_group = int(k)
		}
		if math.round(f32(e.song.notes.pitch[e.slot_note[k]])) == key {
			key_count += 1
			if oldest_key < 0 || e.slot_at[k] > e.slot_at[oldest_key] {
				oldest_key = int(k)
			}
		}
	}
	if l.polyphony > 0 && group_count >= int(l.polyphony) && oldest_group >= 0 {
		slot_cut(e, oldest_group, device.CHOKE_SAMPLES)
	}
	if l.note_polyphony > 0 && key_count >= int(l.note_polyphony) && oldest_key >= 0 && oldest_key != oldest_group {
		device.graph_release_now(slot_state(e, oldest_key))
	}
}

// Plays a slot's note for len(l) more samples, alone (a seek's chase); false
// once it is done.
@(private = "file")
play_slot :: proc(e: ^Engine, w: ^Worker, ti: int, slot: int, l, r: []f32) -> bool {
	return play_graph(e, w, ti, slot, pad_level(e, ti, e.song.notes.pad[e.slot_note[slot]]), l, r)
}

// The song's tempo map node k's beats are on (nil: none, a clip's: 120 bpm).
@(private = "file")
node_tempo :: proc(e: ^Engine, k: int) -> ^song.Tempo_Map {
	pl := e.nodes[k].placement
	return pl >= 0 && int(pl) < len(e.song.placement_tempo) ? &e.song.placement_tempo[pl] : nil
}

// What a voice of track ti playing program `play` reads of its song's
// tempo, where its program reads it: its map, its note's start in its
// song's seconds, the beat that is.
@(private = "file")
voice_tempo :: proc(e: ^Engine, ti: int, play: i32, v: ^device.Graph_Voice) {
	if play < 0 || !e.programs.programs[play].tempo {
		return
	}
	v.tempo = node_tempo(e, ti)
	v.seconds = v.note.time - base.seconds_from_samples(e.nodes[ti].origin)
	v.beat0 = device.song_beat(v.tempo, v.seconds)
}

// A pad's level on track `ti` (Pad_Gain_Set; 1: its own).
@(private = "file")
pad_level :: proc(e: ^Engine, ti: int, pad: u32) -> f32 {
	if pad != 0 {
		for g in e.mix.pad_gains {
			if g.track == i32(ti) && g.pad == pad {
				return f32(g.gain)
			}
		}
	}
	return 1
}

// A slot playing a program, alone (a seek's chase, a choked note's fade):
// as play_slot.
@(private = "file")
play_graph :: proc(e: ^Engine, w: ^Worker, ti, slot: int, level: f32, l, r: []f32) -> bool {
	s := e.song
	state := slot_state(e, slot)
	n := note_from_row(s, int(e.slot_note[slot]))
	v := [1]device.Graph_Voice{{state = state, note = n, seed = s.notes.seed[e.slot_note[slot]], at = e.slot_at[slot], gain = level}}
	voice_tempo(e, ti, device.graph_playing(state), &v[0])
	play := device.graph_playing(state)
	m := len(l)
	if e.slot_choke[slot] != 0 {
		m = min(m, int(e.slot_choke[slot]))
	}
	sc := w.scratch[6 * BLOCK:]
	cl, cr := sc[:m], sc[BLOCK:][:m]
	choked := e.slot_choke[slot] != 0
	if choked {
		slice.zero(cl)
		slice.zero(cr)
		v[0].out_l, v[0].out_r = cl, cr
	} else {
		v[0].out_l, v[0].out_r = l[:m], r[:m]
	}
	device.graph_run(&e.programs, &e.env, play, v[:], m, w.graph)
	e.slot_at[slot] = v[0].at
	if choked {
		left, length := i64(e.slot_choke[slot]), i64(max(e.slot_choke_len[slot], 1))
		for i in 0 ..< m {
			g := dsp.fade_gain(left - i64(i), length, .Linear)
			l[i] += cl[i] * g
			r[i] += cr[i] * g
		}
		e.slot_choke[slot] -= i32(m)
		if e.slot_choke[slot] <= 0 {
			e.slot_note[slot], e.slot_choke[slot] = -1, 0
			return false
		}
	}
	if v[0].done {
		e.slot_note[slot] = -1
		return false
	}
	return true
}

// The voices of a group over one stretch: those not choked, all playing
// one program, in one call of device.graph_run (one process per node per
// chunk for all of them); the choked alone, fading.
@(private = "file")
play_graphs :: proc(e: ^Engine, w: ^Worker, gi: int, l, r: []f32) {
	s := e.song
	run := &e.groups[gi]
	ti := int(s.groups[gi].track)
	// the sounding voices in the order they are summed: by program, then by
	// note; never by slot (which slots are free depends on where blocks fell,
	// and float sums are only the same in the same order)
	Sounding :: struct {
		play: i32,
		note: i32,
		slot: int,
	}
	sounding: [device.MAX_LANES]Sounding = --- // its first n_sounding
	n_sounding := 0
	for k in run.slots.first ..< base.span_end(run.slots) {
		if e.slot_note[k] >= 0 {
			sounding[n_sounding] = {device.graph_playing(slot_state(e, int(k))), e.slot_note[k], int(k)}
			n_sounding += 1
		}
	}
	slice.sort_by(sounding[:n_sounding], proc(a, b: Sounding) -> bool {
		return a.play < b.play || (a.play == b.play && a.note < b.note)
	})
	// a row a voice not choked, in that order: a program's voices one run,
	// played by one call of device.graph_run (a machine's pads: a run each)
	rows := &w.playing
	clear(rows)
	for x in sounding[:n_sounding] {
		k := x.slot
		if e.slot_choke[k] != 0 {
			play_graph(e, w, ti, k, pad_level(e, ti, s.notes.pad[e.slot_note[k]]), l, r)
			continue
		}
		n := note_from_row(s, int(e.slot_note[k]))
		v := device.Graph_Voice{state = slot_state(e, k), note = n, seed = s.notes.seed[e.slot_note[k]], at = e.slot_at[k], out_l = l, out_r = r, gain = pad_level(e, ti, n.pad)}
		voice_tempo(e, ti, x.play, &v)
		append(rows, Playing{v, k, x.play})
	}
	for i := 0; i < len(rows); {
		j := i + 1
		for j < len(rows) && rows.play[j] == rows.play[i] {
			j += 1
		}
		voices := rows.voice[i:j]
		device.graph_run(&e.programs, &e.env, rows.play[i], voices, len(l), w.graph)
		for v, k in voices {
			slot := rows.slot[i + k]
			e.slot_at[slot] = v.at
			if v.done {
				e.slot_note[slot] = -1
			}
		}
		i = j
	}
}


// One block of a voice group, in segments: awake, its voices (split where
// its notes start and where a voice's choke falls, so each lands on its own
// sample); dormant, nothing (the block stays zero) until its next note
// wakes it. It plays at its track's input time. False when the whole
// block was dormant.
@(private = "file")
group_block :: proc(e: ^Engine, w: ^Worker, gi: int, l, r: []f32) -> (wrote: bool) {
	s := e.song
	g := s.groups[gi]
	ti := int(g.track)
	t := s.tracks[ti]
	run := &e.groups[gi]
	n := len(l)
	nd := &e.nodes[e.groups_at + gi]
	input := run.cursor + nd.latency
	// its block is written only where it plays (and the gaps between, once
	// it has): a dormant block is left untouched
	clean := 0
	clear_to :: #force_inline proc(clean: ^int, to: int, l, r: []f32) {
		if to > clean^ {
			slice.zero(l[clean^:to])
			slice.zero(r[clean^:to])
			clean^ = to
		}
	}
	p := s.params[t.instrument]
	mono := device.voice_mono(&p, &e.env)
	end := base.span_end(t.notes)
	next_start :: proc(s: ^song.Song, run: ^Group_Run, end: i32) -> i64 {
		return run.next_note < end ? base.samples_from_seconds(s.notes.time[run.next_note]) : max(i64)
	}
	// the earliest choke still to fall on a sounding voice
	next_cut :: proc(e: ^Engine, run: ^Group_Run) -> i64 {
		at := max(i64)
		for k in run.slots.first ..< base.span_end(run.slots) {
			if e.slot_note[k] >= 0 && e.slot_choke[k] == 0 {
				at = min(at, e.slot_cut_at[k])
			}
		}
		return at
	}
	cuts :: proc(e: ^Engine, run: ^Group_Run, at: i64) {
		for k in run.slots.first ..< base.span_end(run.slots) {
			if e.slot_note[k] >= 0 && e.slot_choke[k] == 0 && e.slot_cut_at[k] <= at {
				slot_cut(e, int(k), device.CHOKE_SAMPLES)
				e.slot_cut_at[k] = max(i64)
			}
		}
	}
	stepped := track_has_controls(e, ti)
	pos := 0
	for pos < n {
		at := input + i64(pos)
		if at >= nd.awake_until && !group_sounding(e, gi) {
			// dormant to its next note; it wakes there
			wake := next_start(s, run, end)
			if wake >= input + i64(n) {
				break
			}
			pos = int(max(wake - input, i64(pos)))
		}
		// awake: voices to where it may sleep again (notes extend that)
		from := pos
		for pos < n {
			if stepped {
				track_lanes_apply(e, gi, input + i64(pos))
			}
			cuts(e, run, input + i64(pos))
			limit := group_sounding(e, gi) ? i64(n) : clamp(nd.awake_until - input, i64(pos), i64(n))
			// (none to come is max(i64): taken to the block's end first, so an input
			// before sample 0, a stream's start, can't overflow it)
			next := clamp(min(next_start(s, run, end), next_cut(e, run), input + limit) - input, i64(pos), limit)
			next = i64(pos + cell_piece(input + i64(pos), int(next) - pos, stepped))
			if int(next) > pos {
				clear_to(&clean, int(next), l, r)
				play_graphs(e, w, gi, l[pos:next], r[pos:next])
				pos = int(next)
			}
			if run.next_note < end && next_start(s, run, end) == input + i64(pos) && pos < n {
				cuts(e, run, input + i64(pos))
				start_note(e, w, gi, run.next_note, mono, input + i64(pos))
				run.next_note = group_next(s, gi, run.next_note + 1)
				continue
			}
			if i64(pos) >= limit {
				break
			}
		}
		if pos > from {
			wrote = true
		}
	}
	if wrote {
		clear_to(&clean, n, l, r)
	}
	run.cursor += i64(n)
	return
}

// One block (the j-th of the chunk) of a track's strip, in segments where
// it is awake (from its notes' starts to their sounds' ends and its chain's
// tail): its groups' voices summed (its node's inputs), then its strip;
// asleep, silence, and it wakes (its effects reset) where its next note
// starts. The input runs `latency` samples ahead of the output, so
// lookahead effects line up. False when the whole block was dormant.
@(private = "file")
track_block :: proc(e: ^Engine, w: ^Worker, ti: int, j: int, l, r: []f32) -> (wrote: bool) {
	s := e.song
	t := s.tracks[ti]
	run := &e.tracks[ti]
	n := len(l)
	nd := &e.nodes[ti]
	input := run.cursor + nd.latency
	heard := node_inputs(e, w, ti, j, l, r)
	end := base.span_end(t.notes)
	next_start :: proc(s: ^song.Song, run: ^Track_Run, end: i32) -> i64 {
		return run.next_note < end ? base.samples_from_seconds(s.notes.time[run.next_note]) : max(i64)
	}
	// silent outside its awake stretches: from `clean` on, once it has
	// written; its groups' sum where it is awake
	clean := 0
	quiet :: proc(clean: ^int, to: int, l, r: []f32) {
		if to > clean^ {
			slice.zero(l[clean^:to])
			slice.zero(r[clean^:to])
		}
		clean^ = max(clean^, to)
	}
	pos := 0
	for pos < n {
		at := input + i64(pos)
		if at >= nd.awake_until {
			// dormant to the next note; it wakes there, its effects fresh
			wake := next_start(s, run, end)
			if wake >= input + i64(n) {
				break
			}
			pos = int(max(wake - input, i64(pos)))
			reset_track_fx(e, w, ti, input + i64(pos))
		}
		// awake: to where it may sleep again (its notes' ends extend that)
		from := pos
		for pos < n {
			limit := clamp(nd.awake_until - input, i64(pos), i64(n))
			pos = int(clamp(min(next_start(s, run, end), input + limit) - input, i64(pos), limit)) // none: max(i64)
			if run.next_note < end && next_start(s, run, end) == input + i64(pos) && pos < n {
				if e.note_end[run.next_note] != min(i64) {
					nd.awake_until = max(nd.awake_until, e.note_end[run.next_note] + nd.tail)
				}
				run.next_note += 1
				continue
			}
			if i64(pos) >= limit {
				break
			}
		}
		if pos > from {
			if !heard {
				slice.zero(l)
				slice.zero(r)
				heard = true
			}
			quiet(&clean, from, l, r)
			kl, kr := w.key_l, w.key_r
			if kl != nil {
				kl, kr = kl[from:pos], kr[from:pos]
			}
			finish_segment(e, w, ti, input + i64(from), l[from:pos], r[from:pos], kl, kr)
			clean = pos
			wrote = true
		}
	}
	if wrote {
		quiet(&clean, n, l, r)
	}
	run.cursor += i64(n)
	return
}

// What follows the voices on an awake stretch of a track (`at`: the song
// sample of l[0]), a channel strip's order: its insert ducks (the bass
// under the kick), its effect chain, then its fader: gain and pan, its
// fader ducks (a clip under the voice), its room dip.
@(private = "file")
finish_segment :: proc(e: ^Engine, w: ^Worker, ti: int, at: i64, l, r: []f32, key_l, key_r: []f32) {
	s := e.song
	t := s.tracks[ti]
	n := len(l)
	ducks := s.sidechains[t.sidechains.first:base.span_end(t.sidechains)]
	for sc in ducks {
		if row := SIDECHAIN_TABLE[sc.mode]; row.duck != nil && !row.fader {
			row.duck(s, sc, at, l, r)
		}
	}
	w.fx_scratch.tempo = node_tempo(e, ti)
	run_fx(e, w, e.nodes[ti].chain, at, l, r, key_l, key_r)
	gain_lane, pan_lane := i32(-1), i32(-1)
	for i in lane_rows(e, e.lanes.tracks[ti]) {
		#partial switch s.automation[i].kind {
		case .Track_Gain:
			gain_lane = i
		case .Track_Pan:
			pan_lane = i
		}
	}
	tm := e.mix.tracks[ti]
	if gain_lane < 0 && pan_lane < 0 && !level_moving(tm.gain, at, n) && !level_moving(tm.pan, at, n) {
		gain := tm.gain.to
		pl, pr := song.PAN_LAW_TABLE[t.pan_law](tm.pan.to)
		gl, gr := f32(gain * pl), f32(gain * pr)
		for i in 0 ..< n {
			l[i] *= gl
		}
		for i in 0 ..< n {
			r[i] *= gr
		}
	} else {
		// moving: the fader's gain and the pan's law per sample
		for start := 0; start < n; start += BLOCK {
			m := min(BLOCK, n - start)
			g := lane_gains(e, w, gain_lane, tm.gain, at + i64(start), m)
			if gain_lane >= 0 {
				// a part's gain_db lane rides on its level (its gain_db, a live
				// edit's glide): the trim, and the automation over it
				for i in 0 ..< m {
					g[i] = f32(level_at(tm.gain, at + i64(start + i)) * f64(g[i]))
				}
			}
			for i in 0 ..< m {
				pan := level_at(tm.pan, at + i64(start + i))
				if pan_lane >= 0 {
					pan = f64(clamp(song.automation_value(s, s.automation[pan_lane], at + i64(start + i)), -1, 1))
				}
				pl, pr := song.PAN_LAW_TABLE[t.pan_law](pan)
				l[start + i] *= g[i] * f32(pl)
				r[start + i] *= g[i] * f32(pr)
			}
		}
	}
	for sc in ducks {
		if row := SIDECHAIN_TABLE[sc.mode]; row.duck != nil && row.fader {
			row.duck(s, sc, at, l, r)
		}
	}
	if t.room != 1 {
		make_room(s, t.room, e.tracks[ti].placement, at, l, r)
	}
}

// A track's chain put at `at`.
@(private = "file")
reset_track_fx :: proc(e: ^Engine, w: ^Worker, ti: int, at: i64) {
	for f in e.fx[e.nodes[ti].chain.first:base.span_end(e.nodes[ti].chain)] {
		reset_fx(e, ti, f, at)
	}
}

// A placed song's window over a block of it: silent outside, its fades at
// its edges (dsp.span_edges, a song never ending: a start after the song's
// own, `origin`, cuts in, and its end always may), as a host's view of it is.
@(private = "file")
apply_window :: proc(w: song.Window, origin: i64, at: i64, l, r: []f32) {
	a := base.samples_from_seconds(w.start)
	b := base.samples_from_seconds(w.stop)
	length := b - a
	fi, fo := dsp.span_edges(base.samples_from_seconds(w.fade_in), base.samples_from_seconds(w.fade_out), a - origin, length, 1, -1)
	for i in 0 ..< len(l) {
		k := at + i64(i) - a
		g: f32 = 0
		if k >= 0 && k < length {
			g = dsp.fade_envelope(k, length, fi, fo, w.curve)
		}
		l[i] *= g
		r[i] *= g
	}
}

// A chain over a block from song sample `at`; an effect a lane moves runs a
// cell at a time, its params the lanes' values for the cell (an effect
// row's options: its controls set, what follows from them derived).
@(private = "file")
run_fx :: proc(e: ^Engine, w: ^Worker, c: base.Span, at: i64, l, r: []f32, key_l: []f32 = nil, key_r: []f32 = nil) {
	s := e.song
	piece :: #force_inline proc(k: []f32, a, b: int) -> []f32 {return k != nil ? k[a:b] : nil}
	for f, i in e.fx[c.first:base.span_end(c)] {
		lanes := lane_rows(e, e.lanes.fx[int(c.first) + i])
		p := e.mix.params[f.device]
		state := e.fx_bytes[f.state.first:base.span_end(f.state)]
		effect := device.DEVICE_TABLE[s.devices[f.device]].effect
		for a := 0; a < len(l); {
			t := at + i64(a)
			b := a + cell_piece(t, len(l) - a, len(lanes) > 0)
			controls := false
			for li in lanes {
				row := s.automation[li]
				v := song.automation_cell_value(s, row, t)
				#partial switch row.kind {
				case .Param:
					p[row.param] = v
				case .Effect_Control:
					device.control_apply(&e.programs, &e.programs.controls[row.ref], v)
					controls = true
				}
			}
			if controls {
				device.program_derive(&e.programs, i32(p[.Program]))
			}
			effect(state, &p, l[a:b], r[a:b], piece(key_l, a, b), piece(key_r, a, b), w.fx_scratch)
			a = b
		}
	}
}

// How each sidechain mode ducks a block (`at`: the song sample of l[0]),
// and where in a track's strip: an insert before its effects (a pumping
// bass), or with its fader after them (under the voice).
Sidechain_Row :: struct {
	duck:  proc(s: ^song.Song, sc: song.Sidechain, at: i64, l, r: []f32),
	fader: bool,
}

SIDECHAIN_TABLE := [song.Sidechain_Mode]Sidechain_Row {
	.None  = {},
	.Hits  = {duck, false},
	.Spans = {duck_spans, true},
}

// The gain the ducks after track `track`'s effects put on it at song sample
// `at` (1: none, or no such track): its fader ducks (a clip under the
// voice) times, for a placed song's track, its placement's duck. What a
// host shows of a mix (onimite's `audio at`).
duck_gain_at :: proc(s: ^song.Song, track: i32, at: i64) -> base.Gain {
	if track < 0 || int(track) >= len(s.tracks) {
		return 1
	}
	l, r := [1]f32{1}, [1]f32{1}
	t := s.tracks[track]
	for sc in s.sidechains[t.sidechains.first:base.span_end(t.sidechains)] {
		if row := SIDECHAIN_TABLE[sc.mode]; row.duck != nil && row.fader {
			row.duck(s, sc, at, l[:], r[:])
		}
	}
	for pl in s.placements {
		if track >= pl.tracks.first && track < base.span_end(pl.tracks) {
			if row := SIDECHAIN_TABLE[pl.duck.mode]; row.duck != nil {
				row.duck(s, pl.duck, at, l[:], r[:])
			}
			break
		}
	}
	return base.Gain(l[0])
}

// Dips the block under the voice tracks' spans (onimite's duck_envelope,
// fframes' duck_under_voice): spans closer than `merge` are merged once in
// mix_end; the gain falls to `floor` over `attack` before a span and comes
// back over `release` after `hold`, per sample on the song's clock.
@(private = "file")
duck_spans :: proc(s: ^song.Song, sc: song.Sidechain, at: i64, l, r: []f32) {
	spans := s.voice_spans[sc.spans.first:base.span_end(sc.spans)]
	if len(spans) == 0 || len(l) == 0 {
		return
	}
	assert(len(l) <= BLOCK)
	n := i64(len(l))
	attack := base.samples_from_seconds(sc.attack)
	hold := base.samples_from_seconds(sc.hold)
	release := base.samples_from_seconds(sc.release)
	tail := hold + release
	// disjoint and sorted, so their ends increase too
	lo_i, hi_i := 0, len(spans)
	for lo_i < hi_i {
		mid := int(uint(lo_i + hi_i) >> 1)
		if spans[mid][1] + tail <= at {
			lo_i = mid + 1
		} else {
			hi_i = mid
		}
	}
	if lo_i >= len(spans) || spans[lo_i][0] - attack >= at + n {
		return
	}
	floor := f32(sc.floor)
	att_f := f32(max(attack, 1))
	rel_f := f32(max(release, 1))
	weight_buf: [BLOCK]f32 = ---
	weight := weight_buf[:len(l)]
	mem.zero_slice(weight)
	for sp in spans[lo_i:] {
		a, b := sp[0], sp[1]
		if a - attack >= at + n {
			break
		}
		lo := max(a - attack, at)
		hi := min(b + tail, at + n)
		for t in lo ..< hi {
			w: f32 = 1
			switch {
			case t < a:
				w = f32(t - (a - attack)) / att_f
			case t >= b + hold:
				w = 1 - f32(t - (b + hold)) / rel_f
			}
			weight[t - at] = max(weight[t - at], w)
		}
	}
	for i in 0 ..< len(l) {
		g := 1 + (floor - 1) * weight[i]
		l[i] *= g
		r[i] *= g
	}
}

// Dips the block to `floor` at each of the source's hits, recovering with
// time constant `release` (synth.lua's sidechain: a gain per 64-sample block
// of the song's own grid, up to 0.5 s after each hit). `at`: the song sample
// of l[0].
@(private = "file")
duck :: proc(s: ^song.Song, sc: song.Sidechain, at: i64, l, r: []f32) {
	B :: SIDECHAIN_BLOCK
	k0 := at / B
	k1 := (at + i64(len(l)) - 1) / B
	g := make([]f32, int(k1 - k0 + 1), context.temp_allocator)
	slice.fill(g, 1)
	window := base.Seconds(0.5 + f64(B) / RATE)
	from_t := base.seconds_from_samples(k0 * B) - window
	to_t := base.seconds_from_samples((k1 + 1) * B)
	// the first note at or after from_t, by the time index
	for idx in song.first_note_at(s, from_t) ..< len(s.by_time) {
		i := s.by_time[idx]
		nt := s.notes.time[i]
		if nt > to_t {
			break
		}
		if s.tracks[s.notes.track[i]].part != sc.part || (sc.pad != 0 && s.notes.pad[i] != sc.pad) || (sc.pitch >= 0 && math.abs(s.notes.pitch[i] - sc.pitch) > 0.01) {
			continue
		}
		j0 := i64(math.floor(f64(nt) * RATE / B))
		for k in max(j0, k0) ..= min(k1, j0 + i64(0.5 * RATE / B)) {
			dt := max(base.seconds_from_samples(k * B) - nt, 0)
			g[k - k0] = min(g[k - k0], f32(1 - (1 - f64(sc.floor)) * math.exp(f64(-dt / sc.release))))
		}
	}
	for i in 0 ..< len(l) {
		l[i] *= g[(at + i64(i)) / B - k0]
	}
	for i in 0 ..< len(r) {
		r[i] *= g[(at + i64(i)) / B - k0]
	}
}

// Dips the block to `room` inside its placement's room spans, with 150 ms
// ramps.
@(private = "file")
make_room :: proc(s: ^song.Song, room: base.Gain, placement: i32, at: i64, l, r: []f32) {
	RAMP :: 0.15
	low := f32(room)
	for span in s.room {
		if span.placement != placement {
			continue
		}
		i0 := max(0, int(math.floor(f64(span.start - RAMP) * RATE)) - int(at))
		i1 := min(len(l), int(math.ceil(f64(span.stop + RAMP) * RATE)) - int(at) + 1)
		for i in i0 ..< i1 {
			t := base.seconds_from_samples(at + i64(i))
			depth := clamp(f64(min(t - (span.start - RAMP), (span.stop + RAMP) - t)) / RAMP, 0, 1)
			g := 1 + (low - 1) * f32(depth)
			l[i] *= g
			r[i] *= g
		}
	}
}

// A worker's temp allocator: the voices and effects may use
// context.temp_allocator, and a lane would otherwise share its thread's.
virtual_scratch :: virtual.Arena

scratch_begin :: proc(a: ^virtual.Arena) -> runtime.Allocator {
	_ = virtual.arena_init_growing(a)
	return virtual.arena_allocator(a)
}

scratch_end :: proc(a: ^virtual.Arena) {virtual.arena_destroy(a)}
