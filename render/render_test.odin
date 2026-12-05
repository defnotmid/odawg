package odawg_render

import "base:runtime"
import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:sync"
import "core:testing"
import analyze "../analyze"
import base "../base"
import spec "../spec"
import song "../song"
import work "deps:oplat/work"

@(private = "file")
SPEC :: `{ key: "A minor", seed: 5, sections: [
	{ name: "a", duration: "2m", bpm: 100, style: "styles/lofi.json", energy: 0.6, chords: "Am7 Fmaj7" },
	{ name: "b", duration: "2m", bpm: 124, style: "styles/house.json", energy: 1, chords: "Am F" } ] }`

@(private = "file")
compose :: proc(t: ^testing.T, arena: ^virtual.Arena) -> ^song.Song {
	_ = virtual.arena_init_growing(arena)
	context.allocator = virtual.arena_allocator(arena)
	s := new(spec.Spec)
	findings := make(base.Findings)
	testing.expect(t, spec.spec_from_json(SPEC, s, &findings))
	add_examples(s, &findings)
	out := new(song.Song)
	testing.expect(t, song.song_from_spec(s, out))
	return out
}

// The samples don't depend on how many workers rendered them, the stems sum
// to the mix, and the mix sounds (finite, not silent).
@(test)
test_render :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	one := output_from_song(s, {stems = true})
	defer output_destroy(&one)
	many := output_on_lanes(s, {}, 9)
	defer output_destroy(&many)
	testing.expect_value(t, one.frames, many.frames)
	same := true
	for i in 0 ..< one.frames {
		same &&= one.left[i] == many.left[i] && one.right[i] == many.right[i]
	}
	testing.expect(t, same)
	worst: f32
	for i in 0 ..< one.frames {
		sum: f32
		for st in one.stems {
			sum += st[0][i]
		}
		worst = max(worst, abs(sum - one.left[i]))
	}
	testing.expectf(t, worst < 1e-5, "stems differ from the mix by %f", worst)
	peak := peak_from_samples(one.left, one.right)
	testing.expectf(t, peak > 0.01 && !math.is_nan(peak) && !math.is_inf(peak), "peak %f", peak)
}

// Streamed in a preview's blocks (800 samples, a 60 fps frame), the song is
// the same samples as rendered in one go.
@(test)
test_blocks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	whole := output_from_song(s, {})
	defer output_destroy(&whole)
	e: Engine
	testing.expect(t, engine_init(&e, s))
	defer engine_destroy(&e)
	l := make([]f32, 800)
	r := make([]f32, 800)
	defer delete(l)
	defer delete(r)
	worst: f32
	for at := 0; at + 800 <= whole.frames; at += 800 {
		engine_process(&e, l, r)
		for i in 0 ..< 800 {
			worst = max(worst, abs(l[i] - whole.left[at + i]), abs(r[i] - whole.right[at + i]))
		}
	}
	testing.expectf(t, worst == 0, "800-sample blocks differ by %e", worst)
}

// On any number of lanes, or one, the export is the same stream, to the
// sample, stems and all, from the start or from an exact seek: which thread
// renders a node, and when, changes nothing.
@(test)
test_threads :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	FROM :: 7.3 // inside section b, from 4.8 s
	one := output_from_song(s, {stems = true})
	defer output_destroy(&one)
	cut := output_from_song(s, {from = FROM, stems = true})
	defer output_destroy(&cut)
	for lanes in ([]int{2, 3, 6, 17}) {
		many := output_on_lanes(s, {stems = true}, lanes)
		defer output_destroy(&many)
		testing.expectf(t, slice.equal(one.slab, many.slab), "on %d lanes the export differs", lanes)
		cut_many := output_on_lanes(s, {from = FROM, stems = true}, lanes)
		defer output_destroy(&cut_many)
		testing.expectf(t, slice.equal(cut.slab, cut_many.slab), "on %d lanes the export from an exact seek differs", lanes)
	}
}

// The lane-code calls a test makes, on `lanes` lanes (work.run_lanes, this
// thread lane 0): lane 0's results.
output_on_lanes :: proc(s: ^song.Song, opts: Options, lanes: int, allocator := context.allocator) -> Output {
	Call :: struct {
		s:         ^song.Song,
		opts:      Options,
		allocator: runtime.Allocator,
		out:       Output,
	}
	call := Call{s, opts, allocator, {}}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		out := output_from_song(c.s, c.opts, c.allocator)
		if lane, _ := work.lane_here(); lane == 0 {
			c.out = out
		}
	}, &call)
	return call.out
}

export_song_on_lanes :: proc(s: ^song.Song, opts: Options, sink: Sink, lanes: int, stop: ^bool = nil) {
	Call :: struct {
		s:    ^song.Song,
		opts: Options,
		sink: Sink,
	}
	call := Call{s, opts, sink}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		export_song(c.s, c.opts, c.sink)
	}, &call, stop)
}

export_into_on_lanes :: proc(s: ^song.Song, opts: Options, mix: [2][]f32, parts: [][2][]f32, lanes: int) {
	Call :: struct {
		s:     ^song.Song,
		opts:  Options,
		mix:   [2][]f32,
		parts: [][2][]f32,
	}
	call := Call{s, opts, mix, parts}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		export_into(c.s, c.opts, c.mix, c.parts)
	}, &call)
}

master_export_on_lanes :: proc(s: ^song.Song, opts: Options, m: Master, sink: Sink, lanes: int, stop: ^bool = nil) -> analyze.Loudness {
	Call :: struct {
		s:    ^song.Song,
		opts: Options,
		m:    Master,
		sink: Sink,
		loud: analyze.Loudness,
	}
	call := Call{s, opts, m, sink, {}}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		loud := master_export(c.s, c.opts, c.m, c.sink)
		if lane, _ := work.lane_here(); lane == 0 {
			c.loud = loud
		}
	}, &call, stop)
	return call.loud
}

tables_build_on_lanes :: proc(s: ^song.Song, tables: []^Table, lanes: int) {
	Call :: struct {
		s:      ^song.Song,
		tables: []^Table,
	}
	call := Call{s, tables}
	work.run_lanes(lanes, proc(data: rawptr) {
		c := (^Call)(data)
		tables_build(c.s, c.tables)
	}, &call)
}

// A stop ends an export on any number of lanes: the sink has had the stream's
// first chunks, in order, the samples of an export that ran on; a stop
// before it starts (from an exact seek too) hands on nothing, and a
// mastered export stops as well.
@(test)
test_stop :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	whole := output_from_song(s, {})
	defer output_destroy(&whole)
	Got :: struct {
		whole:  ^Output,
		stop:   bool,
		after:  int, // the chunks it takes before it stops the export
		took:   int,
		frames: int,
		same:   bool,
	}
	take :: proc(data: rawptr, at: i64, l, r: []f32, _: [][2][]f32) {
		g := (^Got)(data)
		g.same &&= int(at) == g.frames && slice.equal(l, g.whole.left[at:][:len(l)]) && slice.equal(r, g.whole.right[at:][:len(r)])
		g.frames += len(l)
		g.took += 1
		if g.took == g.after {
			sync.atomic_store(&g.stop, true)
		}
	}
	for lanes in ([]int{1, 2, 6}) {
		for after in ([]int{0, 1, 3}) {
			g := Got{whole = &whole, stop = after == 0, after = after, same = true}
			export_song_on_lanes(s, {}, {&g, take}, lanes, &g.stop)
			testing.expectf(t, g.same, "on %d lanes, stopped after %d chunks: the samples differ", lanes, after)
			// a loop that looked before the stop may still take a chunk made
			// ahead (the ring's at most); before it starts, none
			testing.expectf(t, after == 0 ? g.took == 0 : g.took >= after && g.took < after + RING && g.frames < whole.frames, "on %d lanes, stopped after %d chunks: took %d (%d frames)", lanes, after, g.took, g.frames)
		}
		g := Got{whole = &whole, stop = true, same = true}
		export_song_on_lanes(s, {from = 7.3}, {&g, take}, lanes, &g.stop)
		testing.expectf(t, g.took == 0, "on %d lanes, stopped from a seek: took %d", lanes, g.took)
		master_export_on_lanes(s, {}, .Streaming, {&g, take}, lanes, &g.stop)
		testing.expectf(t, g.took == 0, "on %d lanes, stopped mastering: took %d", lanes, g.took)
	}
}

// An engine a stop cut short seeks where it was before it renders again:
// what it plays next is the stream's (within an exact seek's difference).
@(test)
test_stop_resume :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	whole := output_from_song(s, {})
	defer output_destroy(&whole)
	e: Engine
	testing.expect(t, engine_init(&e, s))
	defer engine_destroy(&e)
	Play :: struct {
		e:    ^Engine,
		l, r: []f32,
	}
	play := proc(e: ^Engine, n, lanes: int, stopped: bool) -> (l, r: []f32) {
		p := Play{e, make([]f32, n, context.temp_allocator), make([]f32, n, context.temp_allocator)}
		stop := stopped
		work.run_lanes(lanes, proc(data: rawptr) {
			p := (^Play)(data)
			engine_process(p.e, p.l, p.r)
		}, &p, &stop)
		return p.l, p.r
	}
	FIRST :: 300_000 // in section b
	play(&e, FIRST, 3, false)
	play(&e, 800, 3, true)
	testing.expect(t, e.stopped)
	l, r := play(&e, 4800, 3, false)
	testing.expect(t, !e.stopped)
	worst, peak: f32
	for i in 0 ..< len(l) {
		at := FIRST + 800 + i
		worst = max(worst, abs(l[i] - whole.left[at]), abs(r[i] - whole.right[at]))
		peak = max(peak, abs(whole.left[at]))
	}
	testing.expectf(t, peak > 0.01 && worst < 1e-3, "after a stop: differs by %f (peak %f)", worst, peak)
}

// A seek into a mono voice's slide plays what the stream does: the notes
// sliding into the one sounding are replayed from the first (an
// oscillator's phase carries on through them all), not just those within
// the voice's memory.
@(test)
test_seek_mono :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	_ = virtual.arena_init_growing(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	sp := new(spec.Spec)
	findings := make(base.Findings)
	testing.expect(t, spec.spec_from_json(`{ bpm: 120, key: "C major", gain_db: 0, sections: [ { name: "a", duration: "4m" } ],
		parts: { p: { instrument: { mono: true, portamento: 0.03, velocity: "none", nodes: { out: { class: "Osc", wave: "sawtooth" } } },
			play: [ { range: "a", events: [ { time: 0, note: "C3", duration: 0.55 }, { time: 0.5, note: "D3", duration: 0.55 },
				{ time: 1, note: "E3", duration: 0.55 }, { time: 1.5, note: "G3", duration: 1 }, { time: 3, note: "C3", duration: 0.5 } ] } ] } } }`, sp, &findings))
	s := new(song.Song)
	testing.expect(t, song.song_from_spec(sp, s))
	for f in s.findings {
		testing.expectf(t, f.severity != .Error, "%s: %s", f.path, f.message)
	}
	whole := output_from_song(s, {})
	for from in ([]base.Seconds{1.8, 2.2, 3.2}) {
		cut := output_from_song(s, {from = from, to = 4})
		offset := int(base.samples_from_seconds(from))
		diff: f32
		for v, i in cut.left {
			diff = max(diff, abs(v - whole.left[offset + i]), abs(cut.right[i] - whole.right[offset + i]))
		}
		testing.expectf(t, diff == 0, "from %v s it differs by %g", from, diff)
	}
}

// A range renders the same samples as the whole song does over that range.
@(test)
test_range :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	whole := output_from_song(s, {})
	defer output_destroy(&whole)
	from := s.sections[1].start
	part := output_from_song(s, {from = from, to = from + 2})
	defer output_destroy(&part)
	offset := int(base.samples_from_seconds(from))
	worst: f32
	for i in 0 ..< part.frames {
		worst = max(worst, abs(part.left[i] - whole.left[offset + i]))
	}
	testing.expectf(t, worst < 1e-3, "the range differs by %f", worst)
}

// Mastering for streaming reaches -14 LUFS with true peaks at -1 dBTP, the
// target's master the export's: the song is as it was, and mastered again
// it reaches the same.
@(test)
test_master :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	s := compose(t, &arena)
	devices, chain, master, gain := len(s.devices), len(s.chain), s.master, s.master_gain
	l := master_export_on_lanes(s, {}, .Streaming, {}, 5)
	testing.expectf(t, math.abs(l.integrated + 14) < 0.5, "%f LUFS", l.integrated)
	testing.expectf(t, l.true_peak <= -0.9, "%f dBTP", l.true_peak)
	testing.expect(t, len(s.devices) == devices && len(s.chain) == chain && s.master == master && s.master_gain == gain, "mastering changed the song")
	again := master_export_on_lanes(s, {}, .Streaming, {}, 5)
	testing.expectf(t, again.integrated == l.integrated, "mastered again: %f LUFS, first %f", again.integrated, l.integrated)
}

// A buffer's peak, taken eight lanes at a time, is the plain running
// maximum's: every length up to past a few lanes (each a different tail),
// the peak in either side at any position, negative or positive.
@(test)
test_peak_from_samples :: proc(t: ^testing.T) {
	serial :: proc(l, r: []f32) -> f32 {
		p: f32
		for v in l {
			p = max(p, abs(v))
		}
		for v in r {
			p = max(p, abs(v))
		}
		return p
	}
	buf: [2][1001]f32
	for n in ([]int{0, 1, 2, 3, 7, 8, 9, 15, 16, 17, 23, 40, 1001}) {
		for at in 0 ..< max(n, 1) {
			for side in 0 ..< 2 {
				for i in 0 ..< n {
					buf[0][i] = f32(math.sin(f64(i) * 0.37)) * 0.5
					buf[1][i] = f32(math.cos(f64(i) * 0.71)) * 0.5
				}
				if n > 0 {
					buf[side][at] = at % 2 == 0 ? -0.93 : 0.93
				}
				l, r := buf[0][:n], buf[1][:n]
				if got, want := peak_from_samples(l, r), serial(l, r); got != want {
					testing.expectf(t, false, "length %d, peak at %d of side %d: %v, want %v", n, at, side, got, want)
					return
				}
			}
		}
	}
}
