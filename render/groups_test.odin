package odawg_render

import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"
import base "../base"
import spec "../spec"
import song "../song"

// A machine whose `long` pad rings 2.5 s and whose `stop` pad chokes it:
// twelve long notes a sixteenth apart (with the next bar's, more voices at
// once than a group holds: groups, the notes taking turns), then a stop.
@(private = "file")
CHOKED :: `{ bpm: 120, key: "C major", gain_db: 0, sections: [ { name: "a", duration: "2m" } ],
	parts: { kit: { instrument: { pads: {
		long: { key: 60, instrument: { nodes: { env: { class: "Decay", time: 2.5 }, out: { class: "Osc", wave: "sine", amp: "env", gain_db: -18 } } } },
		stop: { key: 61, choke: [ "long" ], instrument: { nodes: { env: { class: "Decay", time: 0.01 }, out: { class: "Osc", wave: "sine", amp: "env", gain_db: -120 } } } } } },
		play: [ { range: "a", steps: { long: "xxxxxxxxxxxx....", stop: "..............x." } } ] } } }`

// A part of voices ringing 2.5 s, twelve notes a sixteenth apart a bar
// (more voices at once than a group holds), on a machine's pad (`steps`) or
// an instrument of its own (`notes`): its level as compiled, and a lane
// holding it at -30 dB (or none).
@(private = "file")
laned_text :: proc(machine: bool, gain_db: string, lane: bool) -> string {
	voice := strings.concatenate({`{ nodes: { env: { class: "Decay", time: 2.5 }, out: { class: "Osc", wave: "sine", amp: "env", gain_db: `, gain_db, ` } } }`}, context.temp_allocator)
	part := machine ? strings.concatenate({`{ instrument: { pads: { long: { key: 60, instrument: `, voice, ` } } }, play: [ { range: "a", steps: { long: "xxxxxxxxxxxx...." } } ] }`}, context.temp_allocator) : strings.concatenate({`{ instrument: `, voice, `, play: [ { range: "a", notes: "C4 D4 E4 F4 G4 A4 B4 C5 D5 E5 F5 G5 . . . .", subdivision: "16n" } ] }`}, context.temp_allocator)
	path := machine ? "parts/keys/pads/long/out/gain_db" : "parts/keys/out/gain_db"
	automation := lane ? strings.concatenate({`, automation: { "`, path, `": [ [ "a", -30 ], [ "end", -30 ] ] }`}, context.temp_allocator) : ""
	return strings.concatenate({`{ bpm: 120, key: "C major", gain_db: 0, sections: [ { name: "a", duration: "2m" } ], parts: { keys: `, part, ` }`, automation, ` }`})
}

// A lane on an instrument doesn't keep its track to one group: each group
// after the first plays its own copy of the instrument (a machine's pads'
// programs too) and the lane sets every copy, so the voices held at -30 dB
// by a lane play as those compiled at -30 dB, on any pool; and an edit while
// they play (their ring cut to 0.5 s) reaches every copy.
@(test)
test_groups_laned :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	_ = virtual.arena_init_growing(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	compose :: proc(t: ^testing.T, text: string) -> ^song.Song {
		sp := new(spec.Spec)
		findings := make(base.Findings)
		testing.expect(t, spec.spec_from_json(text, sp, &findings))
		s := new(song.Song)
		testing.expect(t, song.song_from_spec(sp, s))
		for f in s.findings {
			testing.expectf(t, f.severity != .Error, "%s: %s", f.path, f.message)
		}
		return s
	}
	worst :: proc(a, b: []f32) -> (d: f32) {
		for v, i in a {
			d = max(d, abs(v - b[i]))
		}
		return
	}
	// an edit at 0.5 s (none: the song as it is), in 800-sample blocks
	played :: proc(t: ^testing.T, s: ^song.Song, frames: int, edit: string) -> []f32 {
		e: Engine
		testing.expect(t, engine_init(&e, s))
		defer engine_destroy(&e)
		out := make([]f32, 2 * frames)
		l, r := make([]f32, 800), make([]f32, 800)
		for at := 0; at + 800 <= frames; at += 800 {
			if at == RATE / 2 && edit != "" {
				row := song.Command_Row{.Param_Set, edit, 0.5}
				testing.expect(t, song.command_apply(s, row))
				engine_sync(&e, row)
			}
			engine_process(&e, l, r)
			copy(out[at:], l)
			copy(out[frames + at:], r)
		}
		return out
	}
	for machine in ([]bool{true, false}) {
		laned := compose(t, laned_text(machine, "-18", true))
		fixed := compose(t, laned_text(machine, "-30", false))
		testing.expect(t, len(laned.automation) > 0 && laned.automation[0].kind == .Control)
		groups := 0
		for g in laned.groups {
			groups += int(g.track) == 0 ? 1 : 0
		}
		testing.expectf(t, groups >= 2, "machine %v, a lane on its instrument: still groups, not %d", machine, groups)
		want := output_from_song(fixed, {})
		got := output_from_song(laned, {})
		testing.expect_value(t, got.frames, want.frames)
		testing.expectf(t, worst(got.slab, want.slab) < 1e-6, "machine %v: held by its lane it differs from compiled by %e", machine, worst(got.slab, want.slab))
		for threads in ([]int{1, 3, 8}) {
			tp := test_pool(threads)
			defer test_pool_free(tp)
			many := output_from_song(laned, {pool = &tp.work_pool})
			testing.expectf(t, slice.equal(got.slab, many.slab), "machine %v: on %d threads the song differs", machine, threads)
		}
		if machine {
			continue // a pad's node isn't a value a command names
		}
		frames := want.frames - want.frames % 800
		before := played(t, laned, frames, "")
		a, b := played(t, laned, frames, "keys/env/time"), played(t, fixed, frames, "keys/env/time")
		testing.expectf(t, worst(a, b) < 1e-6, "edited while it plays, it differs from compiled by %e", worst(a, b))
		testing.expectf(t, worst(a, before) > 1e-3, "the edit changed nothing")
	}
}

// A track sounding more voices than a group holds splits into groups that
// render side by side, and a pad's choke still cuts every voice it chokes,
// whichever group plays it (each voice knows from the note table where it
// is cut): after the stop the kit is silent within the choke's 5 ms. The
// same samples on any pool, in 800-sample blocks, and from an exact seek
// between the long notes and the stop.
@(test)
test_groups_choke :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	_ = virtual.arena_init_growing(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	sp := new(spec.Spec)
	findings := make(base.Findings)
	testing.expect(t, spec.spec_from_json(CHOKED, sp, &findings))
	s := new(song.Song)
	testing.expect(t, song.song_from_spec(sp, s))
	for f in s.findings {
		testing.expectf(t, f.severity != .Error, "%s: %s", f.path, f.message)
	}
	groups := 0
	for g in s.groups {
		groups += int(g.track) == 0 ? 1 : 0
	}
	testing.expectf(t, groups >= 2, "voices overlapping by the dozen: groups, not %d", groups)
	whole := output_from_song(s, {})
	STOP :: 14 * 0.125 // the stop's sixteenth
	level :: proc(o: Output, a, b: f64) -> (peak: f32) {
		for i in int(a * RATE) ..< int(b * RATE) {
			peak = max(peak, abs(o.left[i]), abs(o.right[i]))
		}
		return
	}
	before, after := level(whole, STOP - 0.05, STOP - 0.001), level(whole, STOP + 0.006, 1.99) // bar 2 starts at 2 s
	testing.expectf(t, before > 0.05 && after < 1e-4, "the long voices before the stop %f, after it %f (every group's cut)", before, after)
	for threads in ([]int{1, 3, 8}) {
		tp := test_pool(threads)
		defer test_pool_free(tp)
		many := output_from_song(s, {pool = &tp.work_pool})
		testing.expectf(t, slice.equal(whole.slab, many.slab), "on %d threads the song differs", threads)
	}
	e: Engine
	testing.expect(t, engine_init(&e, s))
	defer engine_destroy(&e)
	l, r := make([]f32, 800), make([]f32, 800)
	worst: f32
	for at := 0; at + 800 <= whole.frames; at += 800 {
		engine_process(&e, l, r)
		for i in 0 ..< 800 {
			worst = max(worst, abs(l[i] - whole.left[at + i]), abs(r[i] - whole.right[at + i]))
		}
	}
	testing.expectf(t, worst == 0, "800-sample blocks differ by %e", worst)
	FROM :: 1.3
	cut := output_from_song(s, {from = FROM, to = base.seconds_from_samples(i64(whole.frames))})
	offset := int(math.round(FROM * RATE))
	diff: f32
	for v, i in cut.left {
		diff = max(diff, abs(v - whole.left[offset + i]), abs(cut.right[i] - whole.right[offset + i]))
	}
	testing.expectf(t, diff == 0, "from a seek it differs by %g", diff)
}
