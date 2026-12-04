// render: a composed song into stereo samples. The engine (engine.odin)
// streams it, in any blocks, from anywhere, its nodes on as many threads as
// it is given; an export is that one stream from its range's start (an exact
// seek there), handed a stretch at a time to a sink (a WAV being written,
// memory, a host's encoder). What an export holds is one stretch, never the
// song, and the samples never depend on how many threads there were.
//
// The calls that render (the engine's walks, the exports, the tables) are
// lane code, on the caller's lanes (oplat's work): every lane makes the
// call, lane 0's arguments are the ones read and only its results count;
// on a thread that is no lane, it runs alone. odawg starts no threads.
package odawg_render

import "base:runtime"
import "core:math"
import work "deps:oplat/work"
import base "../base"
import device "../device"
import song "../song"

RATE :: base.RATE

Options :: struct {
	from:    base.Seconds, // song seconds
	to:      base.Seconds, // song seconds; <= from: the song's end and its tail
	stems:   bool, // hand each stem (stem_count: the parts, the returns, the buses; what the master sums) to the sink too
	mastering: Mastering, // a target's master in place of the song's (master_export)
}

// What an export hands on, a stretch at a time and in order: `at` is the
// sample of l[0] counted from the range's start; stems (when asked) are one
// [2][]f32 per part.
Sink :: struct {
	data: rawptr,
	take: proc(data: rawptr, at: i64, l, r: []f32, stems: [][2][]f32),
}

// Seconds of sound past the last section: release tails and reverbs.
tail_from_song :: proc(s: ^song.Song) -> base.Seconds {
	end := s.duration
	env := song.voice_env(s)
	rings := rings_from_song(s, context.temp_allocator)
	for t, ti in s.tracks {
		p := s.params[t.instrument]
		for i in t.notes.first ..< base.span_end(t.notes) {
			n := note_from_row(s, int(i))
			end = max(end, n.time + device.note_tail(&p, n, &env) + rings[ti])
		}
	}
	return clamp(end - s.duration, 0, 12)
}

// Seconds each node (song.nodes) rings on after its input stops: its
// chain's tail and the longest of what it feeds' (sound, not keys; the
// master's chain runs apart: none here). A track's: its effects, then its
// part's or a bus's, a return it sends to, all the way down.
rings_from_song :: proc(s: ^song.Song, allocator := context.allocator) -> []base.Seconds {
	ring := make([]base.Seconds, len(s.nodes), allocator)
	if len(s.nodes) == 0 {
		return ring
	}
	order, loops := song.graph_order(s, context.temp_allocator)
	looped := make([]bool, len(s.edges), context.temp_allocator)
	for i in loops {
		looped[i] = true
	}
	#reverse for k in order {
		after: base.Seconds
		for x, i in s.edges {
			if x.from == k && x.kind == .Audio && !looped[i] {
				after = max(after, ring[x.to])
			}
		}
		ring[k] = base.Seconds(node_memory(s, int(k)).ring) + after
	}
	return ring
}

// Seconds an exact seek renders before its target: what the node that needs
// most needs (prerolls_from_song).
preroll_from_song :: proc(s: ^song.Song) -> base.Seconds {
	if len(s.nodes) == 0 {
		return 0
	}
	order, loops := song.graph_order(s, context.temp_allocator)
	looped := make([]bool, len(s.edges), context.temp_allocator)
	for i in loops {
		looped[i] = true
	}
	most: i64
	for p in prerolls_from_song(s, order, looped, context.temp_allocator) {
		most = max(most, p)
	}
	return base.seconds_from_samples(most)
}

// Samples an exact seek starts each node (song.nodes) early: its own
// effects' memory (half a second more, at most 8) and the most anything after
// it needs, at most 12 s; `order` the graph's, `looped` its dropped edges.
prerolls_from_song :: proc(s: ^song.Song, order: []i32, looped: []bool, allocator := context.allocator) -> []i64 {
	pre := make([]i64, len(s.nodes), allocator)
	#reverse for k in order {
		after: i64
		for x, i in s.edges {
			if x.from == k && !looped[i] {
				after = max(after, pre[x.to])
			}
		}
		memory := node_memory(s, int(k)).state
		own := memory > 0 ? i64(math.round(min(memory + 0.5, 8) * RATE)) : 0
		pre[k] = min(own + after, 12 * RATE)
	}
	return pre
}

// What node k's chain holds of its input (the master's chain runs apart, in
// its Master_Run: nothing here): its effects' rings and memories in a row.
node_memory :: proc(s: ^song.Song, k: int) -> device.Effect_Memory {
	return s.nodes[k].kind == .Master ? {} : chain_memory(s, song.node_chain(s, k))
}

chain_memory :: proc(s: ^song.Song, c: base.Span) -> (m: device.Effect_Memory) {
	for d in s.chain[c.first:base.span_end(c)] {
		e := song.effect_memory_largest(s, d) // as far as a lane takes it
		m.ring += e.ring
		m.state += e.state
	}
	return
}

note_from_row :: proc(s: ^song.Song, i: int) -> device.Note {
	return song.note_of(s, i)
}

// Streams [from, to) of the song to `sink` in order: one engine, the song as
// one stream, each chunk handed on as it is made, its nodes on the caller's
// lanes. Lane code: lane 0 makes the engine. Returns what the master
// measured (on lane 0). A stop (work.stopped) ends it within a node's
// chunk: the sink has had the chunks before, in order, and the stats mean
// nothing.
export_song :: proc(s: ^song.Song, opts: Options, sink: Sink) -> Master_Stats {
	lane, _ := work.lane_here()
	e: Engine
	stream := Stream{}
	if lane == 0 {
		first := base.samples_from_seconds(max(opts.from, 0))
		to := opts.to > opts.from ? opts.to : s.duration + tail_from_song(s)
		frames := max(0, int(base.samples_from_seconds(to)) - int(first))
		if frames > 0 && len(s.tracks) > 0 && engine_init(&e, s, opts.mastering) {
			stream = {&e, first, frames}
		}
	}
	work.lane_broadcast(&stream)
	if stream.engine == nil {
		return {}
	}
	if stream.first > 0 {
		engine_seek(stream.engine, stream.first, true)
	}
	engine_stream(stream.engine, stream.frames, sink, opts.stems)
	if lane != 0 {
		return {}
	}
	defer engine_destroy(&e)
	return e.master.stats
}

// An export's engine, lane 0's, and the stretch it renders: what every lane
// is handed (engine nil: nothing to render).
@(private = "file")
Stream :: struct {
	engine: ^Engine,
	first:  i64,
	frames: int,
}

// ---- into memory -----------------------------------------------------------------------

// The rendered range in memory: the mix and (when asked) the stems (the
// parts in song.parts order, then the returns, then the buses: what the
// master sums). Only what was asked is held.
Output :: struct {
	from:        base.Seconds,
	frames:      int,
	left, right: []f32,
	stems:       [][2][]f32,
	slab:        []f32,
	stats:       Master_Stats,
}

// Lane code: lane 0 holds the output (the other lanes' is empty) and makes
// the engine. After a stop, what no chunk reached is silence.
output_from_song :: proc(s: ^song.Song, opts: Options, allocator := context.allocator) -> (out: Output) {
	lane, _ := work.lane_here()
	e: Engine
	stream := Stream{}
	if lane == 0 {
		stream = output_plan(&out, &e, s, opts, allocator)
	}
	work.lane_broadcast(&stream)
	if stream.engine == nil {
		return
	}
	if stream.first > 0 {
		engine_seek(stream.engine, stream.first, true)
	}
	engine_process(stream.engine, out.left, out.right, out.stems)
	if lane == 0 {
		out.stats = e.master.stats
		engine_destroy(&e)
	}
	return
}

// output_from_song's on lane 0: its output sized and its engine made.
@(private = "file")
output_plan :: proc(out: ^Output, e: ^Engine, s: ^song.Song, opts: Options, allocator: runtime.Allocator) -> Stream {
	first := base.samples_from_seconds(max(opts.from, 0))
	to := opts.to > opts.from ? opts.to : s.duration + tail_from_song(s)
	out.from = base.seconds_from_samples(first)
	out.frames = max(0, int(base.samples_from_seconds(to)) - int(first))
	parts := opts.stems ? stem_count(s) : 0
	out.slab = make([]f32, 2 * out.frames * (1 + parts), allocator)
	out.left, out.right = out.slab[:out.frames], out.slab[out.frames:][:out.frames]
	out.stems = make([][2][]f32, parts, allocator)
	for i in 0 ..< parts {
		at := 2 * out.frames * (1 + i)
		out.stems[i] = {out.slab[at:][:out.frames], out.slab[at + out.frames:][:out.frames]}
	}
	// the one receive buffer, sized from the song before a sample is made:
	// the master and the stems write into it as they make each chunk
	if out.frames == 0 || len(s.tracks) == 0 || !engine_init(e, s, opts.mastering) {
		return {}
	}
	return {e, first, out.frames}
}

// Exports [opts.from, opts.to) into buffers the caller holds: the mix into
// `mix`, the stems into `parts` (stem_count's order, part p first at p;
// shorter: the rest left out; none: no stems),
// each from the range's first sample and as long as it is (the song is cut
// there). Every lane renders; each stretch is copied in once, in order.
// Lane code, as export_song.
export_into :: proc(s: ^song.Song, opts: Options, mix: [2][]f32, parts: [][2][]f32 = nil) -> Master_Stats {
	Into :: struct {
		mix:   [2][]f32,
		parts: [][2][]f32,
	}
	x := Into{mix, parts}
	o := opts
	o.stems = len(parts) > 0
	if o.to <= o.from {
		o.to = o.from + base.seconds_from_samples(i64(min(len(mix[0]), len(mix[1]))))
	}
	return export_song(s, o, {&x, proc(data: rawptr, at: i64, l, r: []f32, stems: [][2][]f32) {
		x := (^Into)(data)
		m := min(len(l), len(r), len(x.mix[0]) - int(at), len(x.mix[1]) - int(at))
		if m <= 0 {
			return
		}
		copy(x.mix[0][at:][:m], l[:m])
		copy(x.mix[1][at:][:m], r[:m])
		for st, p in stems {
			if p < len(x.parts) {
				sm := min(len(st[0]), len(st[1]), len(x.parts[p][0]) - int(at), len(x.parts[p][1]) - int(at))
				if sm > 0 {
					copy(x.parts[p][0][at:][:sm], st[0][:sm])
					copy(x.parts[p][1][at:][:sm], st[1][:sm])
				}
			}
		}
	}})
}

output_destroy :: proc(out: ^Output, allocator := context.allocator) {
	delete(out.slab, allocator)
	delete(out.stems, allocator)
	out^ = {}
}
