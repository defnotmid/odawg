// odawg: songs from JSON specs on the command line, with onimite's verbs.
// Every command is a row of COMMAND_TABLE; arguments are parsed once into
// Args and dispatched in one place.
//
//     odawg render song.json -o song.wav [--range drop] [--master streaming] [--stems DIR] [--float]
//     odawg timeline song.json [--json]
//     odawg show song.json parts/bass | sections/drop
//     odawg show instrument/MonoSynth
//     odawg at song.json drop@1m
//     odawg inspect song.json [--range drop]
//     odawg analyze song.json [--master streaming] [--reference ref.wav] [--json]
package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import analyze "deps:odawg/analyze"
import assets "deps:odawg/assets"
import base "deps:odawg/base"
import check "deps:odawg/check"
import device "deps:odawg/device"
import render "deps:odawg/render"
import song "deps:odawg/song"
import spec "deps:odawg/spec"
import tempo "deps:odawg/tempo"
import theory "deps:odawg/theory"
import work "deps:oplat/work"

Args :: struct {
	positional: [dynamic]string,
	out:        string,
	range:      string,
	master:     string,
	stems:      string,
	reference:  string,
	float:      bool,
	json:       bool,
	verify:     bool,
	balance:    bool,
	threads:    int,
	lanes:      int, // what a load or a render runs on (--threads; 0: one per core)
}

// The flags as rows: their spellings, what they hold (a text and a number
// take the next argument; a switch is set by itself), the field of Args.
Flag_Kind :: enum u8 {
	Text,
	Number,
	Switch,
}

Flag_Row :: struct {
	names:  []string,
	kind:   Flag_Kind,
	offset: uintptr,
}

FLAG_TABLE := []Flag_Row {
	{{"-o", "--out"}, .Text, offset_of(Args, out)},
	{{"--range"}, .Text, offset_of(Args, range)},
	{{"--master"}, .Text, offset_of(Args, master)},
	{{"--stems"}, .Text, offset_of(Args, stems)},
	{{"--reference"}, .Text, offset_of(Args, reference)},
	{{"--threads"}, .Number, offset_of(Args, threads)},
	{{"--float"}, .Switch, offset_of(Args, float)},
	{{"--json"}, .Switch, offset_of(Args, json)},
	{{"--verify"}, .Switch, offset_of(Args, verify)},
	{{"--balance"}, .Switch, offset_of(Args, balance)},
}

Command_Row :: struct {
	name:  string,
	usage: string,
	about: string,
	run:   proc(a: ^Args) -> bool,
}

COMMAND_TABLE := []Command_Row {
	{"render", "render SPEC -o OUT.wav [--range R] [--master streaming|podcast|broadcast|web] [--stems DIR] [--float]", "the mix (and a WAV per stem with --stems: each part, return and bus)", run_render},
	{"timeline", "timeline SPEC [--json]", "sections (start, bars, tempo, style), parts and tracks, markers, findings", run_timeline},
	{"show", "show SPEC PATH", "one thing: sections/NAME, parts/NAME (its notes, its instrument's controls, its effects), returns/NAME, buses/NAME (their effects); or instrument/NAME (a built-in row, to copy)", run_show},
	{"at", "at SPEC POSITION", "what plays at a position: the section and bar, the chord, the notes sounding", run_at},
	{"inspect", "inspect SPEC [--range R] [--balance]", "renders and reports: findings from the spec, the form and the sound; --balance: every part's LU under the mix in every section", run_inspect},
	{"analyze", "analyze SPEC [--master M] [--reference REF.wav] [--json]", "what the sound is made of, per section, for the mix and every stem: loudness, true peak, crest, stereo width, 31 third-octave bands, the parts crowding each other; beside a reference recording's", run_analyze},
	{"sets", "sets", "the sample sets in the register: what each is, its licence and size", run_sets},
	{"fetch", "fetch [SPEC|SET ...] [--verify]", "downloads now what a render would on first use: what a song's notes reach, from the register and its sources, each file checked against its pin and decoded; a set by name, all of it (every set when nothing is named); --verify hashes what is already on disk", run_fetch},
	{"credits", "credits SPEC|SET ...", "what to credit for the sample sets and sources a song plays", run_credits},
	{"pin", "pin SPEC", "fetches what the song plays from its sources and writes their pins (SHA-256 and size per file)", run_pin},
	{"bench", "bench SPEC ... [-o OUT.f32]", "how fast songs render on one core (seconds of sound per CPU second), the mix written raw to compare", run_bench},
	{"sfz-check", "sfz-check FILE|DIR ...", "reads SFZ files (their includes from beside them): per file what it doesn't read; then every opcode they use, how many files use it, and how odawg plays it", run_sfz_check},
}

main :: proc() {
	argv := os.args[1:]
	if len(argv) == 0 || argv[0] == "-h" || argv[0] == "--help" {
		usage()
		return
	}
	a: Args
	args: for i := 1; i < len(argv); i += 1 {
		for row in FLAG_TABLE {
			if !slice.contains(row.names, argv[i]) {
				continue
			}
			field := rawptr(uintptr(&a) + row.offset)
			if row.kind == .Switch {
				(^bool)(field)^ = true
				continue args
			}
			i += 1
			if i >= len(argv) {
				fmt.eprintfln("odawg: %s takes a value", argv[i - 1])
				os.exit(2)
			}
			value := argv[i]
			if row.kind == .Number {
				(^int)(field)^ = int(f64_from(value))
			} else {
				(^string)(field)^ = value
			}
			continue args
		}
		append(&a.positional, argv[i])
	}
	// the lanes every load and render runs on, this thread lane 0 (one of
	// --threads; 0: one per core)
	a.lanes = a.threads > 0 ? a.threads : os.get_processor_core_count()
	for c in COMMAND_TABLE {
		if c.name == argv[0] {
			if !c.run(&a) {
				os.exit(1)
			}
			return
		}
	}
	fmt.eprintfln("odawg: no command %q", argv[0])
	usage()
	os.exit(2)
}

usage :: proc() {
	fmt.println("odawg: songs from specs, in Tone.js's vocabulary\n")
	for c in COMMAND_TABLE {
		fmt.printfln("  odawg %s\n      %s", c.usage, c.about)
	}
}

f64_from :: proc(s: string) -> f64 {
	l, ok := tempo.length_from_string(strings.concatenate({s, "s"}, context.temp_allocator), 4)
	return ok ? l.value : 0
}

// ---- loading -----------------------------------------------------------------------

Loaded :: struct {
	arena:    virtual.Arena,
	spec:     spec.Spec,
	song:     song.Song,
	bank:     device.Bank, // the sample sets its Samplers play (fetched on first use)
	findings: base.Findings,
}

// Reads and composes the spec named by the first positional argument; the
// findings so far go to stderr.
load :: proc(a: ^Args, l: ^Loaded, pinning := false) -> bool {
	if len(a.positional) == 0 {
		fmt.eprintln("odawg: give a spec (song.json)")
		return false
	}
	path := a.positional[0]
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("odawg: can't read %s", path)
		return false
	}
	if virtual.arena_init_growing(&l.arena) != nil {
		return false
	}
	context.allocator = virtual.arena_allocator(&l.arena)
	l.findings = make(base.Findings)
	if !spec.spec_from_json(string(text), &l.spec, &l.findings) {
		print_findings(l.findings[:])
		return false
	}
	// the song's own files are from its folder: style files read in first,
	// then its sample sets declared (names to ids: the register's, its
	// own, SFZ files), then only the zones the notes reach loaded (the
	// register's fetched on first use) and the song given its own view
	host := assets.Bank_Host{root = filepath.dir(path), pinning = pinning, verify = a.verify}
	read_style_files(&host, &l.spec, &l.findings)
	assets.bank_declare_spec(&l.bank, &l.spec, &l.findings, &host)
	ok := song.song_from_spec(&l.spec, &l.song, &l.bank)
	if ok {
		Song_Load :: struct {
			l:    ^Loaded,
			host: ^assets.Bank_Host,
		}
		call := Song_Load{l, &host}
		work.run_lanes(a.lanes, proc(data: rawptr) {
			c := (^Song_Load)(data)
			assets.song_load(&c.l.song, &c.l.bank, &c.l.findings, host = c.host)
		}, &call)
	}
	append(&l.findings, ..l.song.findings[:])
	return ok
}

// The files a spec reads beside itself (style files, instrument files),
// from its folder or its sources, into it.
read_style_files :: proc(host: ^assets.Bank_Host, s: ^spec.Spec, findings: ^base.Findings) {
	assets.spec_read_files(s, findings, host)
}

SEVERITY_NAMES := [base.Severity]string {
	.Info    = "info",
	.Warning = "warning",
	.Error   = "error",
}

print_findings :: proc(fs: []base.Finding) {
	for f in fs {
		fmt.eprintfln("%s %s: %s", SEVERITY_NAMES[f.severity], f.code, f.message)
	}
}

// ---- on the command's lanes ----------------------------------------------------------

// render.master_export on the command's lanes: lane 0's loudness.
master_export_on_lanes :: proc(a: ^Args, s: ^song.Song, opts: render.Options, m: render.Master, sink: render.Sink) -> analyze.Loudness {
	Call :: struct {
		s:    ^song.Song,
		opts: render.Options,
		m:    render.Master,
		sink: render.Sink,
		loud: analyze.Loudness,
	}
	call := Call{s, opts, m, sink, {}}
	work.run_lanes(a.lanes, proc(data: rawptr) {
		c := (^Call)(data)
		loud := render.master_export(c.s, c.opts, c.m, c.sink)
		if lane, _ := work.lane_here(); lane == 0 {
			c.loud = loud
		}
	}, &call)
	return call.loud
}

// render.export_song on the command's lanes.
export_song_on_lanes :: proc(a: ^Args, s: ^song.Song, opts: render.Options, sink: render.Sink) {
	Call :: struct {
		s:    ^song.Song,
		opts: render.Options,
		sink: render.Sink,
	}
	call := Call{s, opts, sink}
	work.run_lanes(a.lanes, proc(data: rawptr) {
		c := (^Call)(data)
		render.export_song(c.s, c.opts, c.sink)
	}, &call)
}

// ---- commands ----------------------------------------------------------------------

run_render :: proc(a: ^Args) -> bool {
	l: Loaded
	if !load(a, &l) {
		return false
	}
	print_findings(l.findings[:])
	if base.has_errors(l.findings[:]) {
		return false
	}
	if a.out == "" {
		fmt.eprintln("odawg render: give -o OUT.wav")
		return false
	}
	s := &l.song
	opts := render.Options{}
	if a.range != "" {
		b0, b1, ok := song.beats_from_range(s, a.range)
		if !ok {
			fmt.eprintfln("odawg render: %q is not a range of the song", a.range)
			return false
		}
		opts.from, opts.to = tempo.seconds_from_beat(&s.tempo, b0), tempo.seconds_from_beat(&s.tempo, b1)
	}
	m := render.Master.None
	if a.master != "" {
		found: bool
		m, found = render.master_from_name(a.master)
		if !found {
			fmt.eprintfln("odawg render: master %q is not streaming, web, podcast, broadcast or none", a.master)
			return false
		}
	}
	// the mix (and each stem) written as the export streams it: nothing held
	Files :: struct {
		mix:   render.Wav_Writer,
		stems: []render.Wav_Writer,
	}
	files: Files
	if !render.wav_open(&files.mix, a.out, a.float) {
		fmt.eprintfln("odawg render: can't write %s", a.out)
		return false
	}
	opts.stems = a.stems != ""
	if opts.stems {
		os.make_directory(a.stems)
		// a WAV per stem: each part, return and bus the master sums
		files.stems = make([]render.Wav_Writer, render.stem_count(s))
		for &w, i in files.stems {
			stem, _ := filepath.join({a.stems, strings.concatenate({render.stem_name(s, i), ".wav"}, context.temp_allocator)}, context.temp_allocator)
			render.wav_open(&w, stem, a.float)
		}
	}
	loud := master_export_on_lanes(a, s, opts, m, {&files, proc(data: rawptr, at: i64, l, r: []f32, stems: [][2][]f32) {
		files := (^Files)(data)
		render.wav_push(&files.mix, l, r)
		for st, i in stems {
			render.wav_push(&files.stems[i], st[0], st[1])
		}
	}})
	frames := files.mix.frames
	ok := render.wav_close(&files.mix)
	for &w in files.stems {
		closed := render.wav_close(&w)
		ok = ok && closed
	}
	if !ok {
		fmt.eprintfln("odawg render: writing %s failed", a.out)
		return false
	}
	fmt.printfln("%s: %.2fs, %.1f LUFS, %.1f dBTP", a.out, f64(frames) / render.RATE, loud.integrated, loud.true_peak)
	return true
}

Timeline_Section :: struct {
	name:          string,
	start, stop:   base.Seconds,
	bars:          int,
	bpm:           [2]f64,
	beats_per_bar: int,
	style:         string,
	energy:        f64,
	chords:        string,
	transition:    string,
}

// A gain as the reports write a level: dB, silence at render.FLOOR_DB (JSON
// has no -inf).
level_db :: proc(g: base.Gain) -> f64 {
	return max(f64(base.gain_to_db(g)), render.FLOOR_DB)
}

Timeline_Track :: struct {
	part, variant, instrument: string,
	notes:                     int,
	gain_db:                   f64, // written as analyze writes a level: silence at render.FLOOR_DB
}

Timeline :: struct {
	name:     string,
	duration: base.Seconds,
	key:      string,
	sections: []Timeline_Section,
	tracks:   []Timeline_Track,
	markers:  []song.Marker,
	lanes:    []Timeline_Lane,
	findings: []base.Finding,
}

// A lane as written: its path and its points (seconds, value, curve).
Timeline_Lane :: struct {
	path:   string,
	points: []Timeline_Point,
}

Timeline_Point :: struct {
	seconds: base.Seconds,
	value:   f32,
	curve:   string,
}

timeline_from_song :: proc(l: ^Loaded) -> Timeline {
	s := &l.song
	t := Timeline{name = s.name, duration = s.duration, key = l.spec.key, markers = s.markers[:], findings = l.findings[:]}
	sections := make([dynamic]Timeline_Section)
	for sec in s.sections {
		b := strings.builder_make()
		for c, i in s.chords[sec.chords.first:base.span_end(sec.chords)] {
			fmt.sbprintf(&b, "%s%s", i > 0 ? " " : "", chord_name(c))
		}
		append(&sections, Timeline_Section{sec.name, sec.start, sec.stop, sec.bars, {sec.bpm0, sec.bpm1}, sec.beats_per_bar, song.style_name(s, sec.style), sec.energy, strings.to_string(b), song.TRANSITIONS[sec.transition].name})
	}
	tracks := make([dynamic]Timeline_Track)
	for tr, ti in s.tracks {
		append(&tracks, Timeline_Track{s.parts[tr.part], song.style_name(s, tr.style), s.labels[tr.instrument], song.track_note_count(s, ti), level_db(tr.gain)})
	}
	lanes := make([dynamic]Timeline_Lane)
	for a in s.automation {
		if len(lanes) > 0 && lanes[len(lanes) - 1].path == a.path {
			continue // a part's lane is a row per track: listed once
		}
		points := make([dynamic]Timeline_Point)
		for pt in s.automation_points[a.points.first:base.span_end(a.points)] {
			p := Timeline_Point{base.seconds_from_samples(pt.at), pt.value, song.AUTOMATION_CURVE_NAMES[pt.curve]}
			if song.AUTOMATION_LEVELS[a.kind] {
				// a level's lane, kept as gains: in dB as written (to 1e-4 dB), even
				// in dB unless it steps
				p.value = f32(math.round(level_db(base.Gain(pt.value)) * 1e4) / 1e4)
				p.curve = pt.curve == .Step ? p.curve : song.AUTOMATION_CURVE_NAMES[.Linear]
			}
			append(&points, p)
		}
		append(&lanes, Timeline_Lane{a.path, points[:]})
	}
	t.sections, t.tracks, t.lanes = sections[:], tracks[:], lanes[:]
	return t
}

chord_name :: proc(c: theory.Chord) -> string {
	return theory.string_from_chord(c)
}

run_timeline :: proc(a: ^Args) -> bool {
	l: Loaded
	if !load(a, &l) {
		print_findings(l.findings[:])
		return false
	}
	context.allocator = virtual.arena_allocator(&l.arena)
	t := timeline_from_song(&l)
	if a.json {
		b, _ := json.marshal(t, {pretty = true})
		fmt.println(string(b))
		return true
	}
	fmt.printfln("song %s  %s  %.2fs", t.name, t.key, t.duration)
	for sec in t.sections {
		bpm := sec.bpm[0] == sec.bpm[1] ? fmt.tprintf("%.1f", sec.bpm[0]) : fmt.tprintf("%.1f->%.1f", sec.bpm[0], sec.bpm[1])
		span := fmt.tprintf("%.2fs..%.2fs", sec.start, sec.stop)
		bars := fmt.tprintf("%d bars of %d", sec.bars, sec.beats_per_bar)
		fmt.printfln("  section %-10s %-18s %-13s %-12s bpm  %-9s energy %.2f  %s%s", sec.name, span, bars, bpm, sec.style, sec.energy, sec.chords, sec.transition != "" ? fmt.tprintf("  (into: %s)", sec.transition) : "")
	}
	for m in t.markers {
		fmt.printfln("  marker  %-10s %.2fs", m.name, m.seconds)
	}
	for tr in t.tracks {
		fmt.printfln("  track   %-10s %-10s %-14s %-11s %+.1f dB", tr.part, tr.variant, tr.instrument, fmt.tprintf("%d notes", tr.notes), tr.gain_db)
	}
	for lane in t.lanes {
		b := strings.builder_make()
		for pt, i in lane.points {
			fmt.sbprintf(&b, "%s%.2fs %g%s", i > 0 ? ", " : "", pt.seconds, pt.value, pt.curve != "linear" ? fmt.tprintf(" (%s)", pt.curve) : "")
		}
		fmt.printfln("  lane    %-34s %s", lane.path, strings.to_string(b))
	}
	print_findings(t.findings)
	return true
}

run_show :: proc(a: ^Args) -> bool {
	if len(a.positional) >= 1 && strings.has_prefix(a.positional[len(a.positional) - 1], "instrument/") {
		name := a.positional[len(a.positional) - 1][len("instrument/"):]
		text, ok := spec.tone_row_text(name)
		if !ok {
			fmt.eprintfln("odawg show: no built-in instrument %q (%s)", name, strings.join(spec.tone_row_names(), ", ", context.temp_allocator))
			return false
		}
		fmt.println(text)
		return true
	}
	l: Loaded
	if !load(a, &l) || len(a.positional) < 2 {
		print_findings(l.findings[:])
		if len(a.positional) < 2 {
			fmt.eprintln("odawg show: give a path: sections/NAME or parts/NAME")
		}
		return false
	}
	context.allocator = virtual.arena_allocator(&l.arena)
	s := &l.song
	path := a.positional[1]
	slash := strings.index_byte(path, '/')
	if slash < 0 {
		fmt.eprintfln("odawg show: %q: sections/NAME or parts/NAME", path)
		return false
	}
	group, name := path[:slash], path[slash + 1:]
	switch group {
	case "sections":
		i := song.section_from_name(s, name)
		if i < 0 {
			fmt.eprintfln("odawg show: no section %q", name)
			return false
		}
		t := timeline_from_song(&l)
		b, _ := json.marshal(t.sections[i], {pretty = true})
		fmt.println(string(b))
	case "parts":
		found := false
		for p, pi in s.parts {
			if p != name {
				continue
			}
			found = true
			for tr, ti in s.tracks {
				if int(tr.part) != pi {
					continue
				}
				fmt.printfln("track %s/%s  %s  %d notes  %+.1f dB  pan %.2f", p, song.style_name(s, tr.style), s.labels[tr.instrument], song.track_note_count(s, ti), level_db(tr.gain), tr.pan)
				// its instrument's controls (a Param_Set command sets one by its path)
				if program := i32(s.params[tr.instrument][.Program]); program >= 0 {
					c := s.programs.programs[program].controls
					for k in c.first ..< base.span_end(c) {
						fmt.printfln("  control %s/%s = %g", p, s.programs.control_names[k], s.programs.controls[k].value)
					}
				}
				print_chain(s, tr.chain, strings.concatenate({p, "/effects"}))
				for i in tr.notes.first ..< base.span_end(tr.notes) {
					n := s.notes[i]
					fmt.printfln("  %8.3fs  beat %7.2f  %-8s %.3fs  vel %.2f", n.time, n.beat, song.note_name(s, n.pad, n.pitch), n.duration, n.velocity)
				}
			}
		}
		if !found {
			fmt.eprintfln("odawg show: no part %q", name)
			return false
		}
	case "returns", "buses":
		node, ok := song.node_ref_from_name(s, name)
		if !ok || (node.kind != .Return && node.kind != .Bus) || (group == "returns") != (node.kind == .Return) {
			fmt.eprintfln("odawg show: no %s %q", group[:len(group) - 1], name)
			return false
		}
		fmt.printfln("%s %s", group[:len(group) - 1], name)
		print_chain(s, song.NODE_CHAIN[node.kind](s, node.ref), path)
	case:
		fmt.eprintfln("odawg show: %q: sections/NAME, parts/NAME, returns/NAME or buses/NAME", path)
		return false
	}
	return true
}

// A chain's effects in order, each by the label a lane or a command names
// it by: a built-in with the values of what it reads, an effect row with
// its controls (its options, its base rows' merged in) as compiled.
@(private = "file")
print_chain :: proc(s: ^song.Song, chain: base.Span, prefix: string) {
	for d, i in s.chain[chain.first:base.span_end(chain)] {
		label := s.labels[d] != "" ? s.labels[d] : fmt.tprint(i + 1)
		row := device.DEVICE_TABLE[s.devices[d]]
		if row.program {
			fmt.printfln("  effect %d  %s  (an effect row)", i + 1, label)
			if program := i32(s.params[d][.Program]); program >= 0 {
				c := s.programs.programs[program].controls
				for k in c.first ..< base.span_end(c) {
					fmt.printfln("    control %s/%s/%s = %g", prefix, label, s.programs.control_names[k], s.programs.controls[k].value)
				}
			}
			continue
		}
		fmt.printfln("  effect %d  %s", i + 1, label)
		for q in row.reads {
			pr := device.PARAM_TABLE[q]
			if pr.path == "" {
				continue
			}
			if v := int(s.params[d][q]); pr.unit == .Choice && v >= 0 && v < len(pr.choices) {
				fmt.printfln("    param %s/%s/%s = %s", prefix, label, pr.path, pr.choices[v])
			} else {
				fmt.printfln("    param %s/%s/%s = %g", prefix, label, pr.path, s.params[d][q])
			}
		}
	}
}

run_at :: proc(a: ^Args) -> bool {
	l: Loaded
	if !load(a, &l) || len(a.positional) < 2 {
		print_findings(l.findings[:])
		if len(a.positional) < 2 {
			fmt.eprintln("odawg at: give a position (drop@1m, 12.5s)")
		}
		return false
	}
	s := &l.song
	t, ok := song.seconds_from_position(s, a.positional[1])
	if !ok {
		fmt.eprintfln("odawg at: %q is not a position in the song", a.positional[1])
		return false
	}
	place, inside := song.place_from_seconds(s, t)
	if !inside {
		fmt.printfln("%.3fs: outside the song (0..%.2fs)", t, s.duration)
		return true
	}
	b := tempo.beat_from_seconds(&s.tempo, t)
	fmt.printfln("%.3fs  section %s bar %d beat %.2f (%.0f%% through)  %.1f bpm  chord %s", t, place.name, place.bar + 1, place.beat + 1, place.progress * 100, tempo.bpm_from_beat(&s.tempo, b), chord_name(song.chord_from_beat(s, b)))
	for n in song.notes_at(s, t) {
		fmt.printfln("  %-10s %-8s from %.3fs  %s", n.part, n.note, n.time, n.held ? "held" : "ringing")
	}
	return true
}

run_inspect :: proc(a: ^Args) -> bool {
	l: Loaded
	ok := load(a, &l)
	if !ok || base.has_errors(l.findings[:]) {
		print_findings(l.findings[:])
		return false
	}
	s := &l.song
	opts := render.Options{}
	if a.range != "" {
		b0, b1, in_song := song.beats_from_range(s, a.range)
		if !in_song {
			fmt.eprintfln("odawg inspect: %q is not a range of the song", a.range)
			return false
		}
		opts.from, opts.to = tempo.seconds_from_beat(&s.tempo, b0), tempo.seconds_from_beat(&s.tempo, b1)
	}
	context.allocator = virtual.arena_allocator(&l.arena)
	// measured as it streams, the parts' stems with it (none kept whole)
	opts.stems = true
	m: check.Measuring
	check.measuring_init(&m, s, from = opts.from)
	defer check.measuring_destroy(&m)
	export_song_on_lanes(a, s, opts, {data = &m, take = proc(data: rawptr, at: i64, l, r: []f32, stems: [][2][]f32) {
			check.measuring_push((^check.Measuring)(data), l, r, stems)
		}})
	measures := check.measures_from(&m)
	check.findings_from_measures(s, &measures, &l.findings)
	print_findings(l.findings[:])
	if a.balance {
		print_balance(s, check.balance_from_measures(s, &measures))
	}
	return !base.has_errors(l.findings[:])
}

// The balance table: a row a part, a column a section and one for the
// song: how far under the mix it sits there (LU), then its peak (dBFS) to
// tell a quiet part from a hit that lands; "·" where it has no notes, "-"
// where it has notes and no sound.
print_balance :: proc(s: ^song.Song, rows: []check.Balance_Row) {
	per := len(s.sections) + 1
	if len(rows) == 0 {
		fmt.println("balance: no part measured")
		return
	}
	for table in 0 ..< 2 {
		fmt.println(table == 0 ? "balance: LU under the mix (· no notes there, - silent)" : "balance: peak dBFS")
		fmt.printf("%-22s", "part")
		for sec in s.sections {
			fmt.printf(" %8s", sec.name[:min(len(sec.name), 8)])
		}
		fmt.printf(" %8s\n", "song")
		for i in 0 ..< len(rows) / per {
			label := s.parts[i]
			if s.roles[i] != .None {
				label = fmt.tprintf("%s (%s)", s.parts[i], song.PART_ROLE_NAMES[s.roles[i]])
			}
			fmt.printf("%-22s", label[:min(len(label), 22)])
			for b in rows[i * per:][:per] {
				cell := "·"
				if b.plays {
					cell = math.is_inf(b.lufs) ? "-" : fmt.tprintf("%.1f", table == 0 ? b.under : b.peak_db)
				}
				fmt.printf(" %8s", cell)
			}
			fmt.println()
		}
	}
}

// Each song rendered whole on one core (on this thread, no lanes), timed:
// the realtime factor is seconds of sound per second of that core. With -o
// the last song's mix is written as raw interleaved f32, to compare runs.
run_bench :: proc(a: ^Args) -> bool {
	if len(a.positional) == 0 {
		fmt.eprintln("odawg bench: give one or more SPECs")
		return false
	}
	total_sound, total_cpu: f64
	for path in a.positional {
		one := Args{positional = make([dynamic]string, context.temp_allocator)}
		append(&one.positional, path)
		l: Loaded
		load_began := time.tick_now()
		if !load(&one, &l) {
			return false
		}
		load_ms := time.duration_milliseconds(time.tick_since(load_began))
		s := &l.song
		frames := render.frames_from_song(s)
		Sink :: struct {
			out:  ^[dynamic]f32,
			keep: bool,
		}
		out := make([dynamic]f32, context.temp_allocator)
		x := Sink{&out, a.out != ""}
		began := time.tick_now()
		render.export_song(s, {}, {&x, proc(data: rawptr, at: i64, l, r: []f32, stems: [][2][]f32) {
			x := (^Sink)(data)
			if x.keep {
				for i in 0 ..< len(l) {
					append(x.out, l[i], r[i])
				}
			}
		}})
		cpu := time.duration_seconds(time.tick_since(began))
		sound := f64(frames) / render.RATE
		total_sound += sound
		total_cpu += cpu
		// exact seeks spread over the song, each then a preview's block
		e: render.Engine
		render.engine_init(&e, s)
		block := make([]f32, 2 * 800, context.temp_allocator)
		SEEKS :: 40
		seek_began := time.tick_now()
		for k in 0 ..< SEEKS {
			render.engine_seek(&e, i64(frames) * i64(k) / SEEKS, true)
			render.engine_process(&e, block[:800], block[800:])
		}
		seek_ms := time.duration_milliseconds(time.tick_since(seek_began)) / SEEKS
		render.engine_destroy(&e)
		fmt.printfln("%-40s loaded in %.0f ms; %.1fs of sound in %.2fs: %.1fx realtime; an exact seek %.1f ms", filepath.base(path), load_ms, sound, cpu, sound / cpu, seek_ms)
		if a.out != "" {
			if err := os.write_entire_file(a.out, slice.to_bytes(out[:])); err != nil {
				fmt.eprintfln("odawg bench: can't write %s", a.out)
				return false
			}
		}
	}
	fmt.printfln("%-40s %.1fs of sound in %.2fs: %.1fx realtime", "all", total_sound, total_cpu, total_sound / total_cpu)
	return true
}

run_sfz_check :: proc(a: ^Args) -> bool {
	paths := make([dynamic]string)
	for p in a.positional {
		collect :: proc(path: string, out: ^[dynamic]string) {
			if os.is_dir(path) {
				entries, err := os.read_all_directory_by_path(path, context.temp_allocator)
				if err != nil {
					return
				}
				for e in entries {
					collect(e.fullpath, out)
				}
				return
			}
			// `/` separated, as an SFZ's includes are read (spec.sfz_read)
			if strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".sfz") {
				p, _ := filepath.replace_separators(path, '/', context.allocator)
				append(out, p)
			}
		}
		collect(p, &paths)
	}
	slice.sort(paths[:])
	// a file another includes is checked as part of it, not alone (an
	// include's path is from the instrument's first file: any file whose
	// path ends with it)
	included := make([dynamic]string)
	for path in paths {
		text, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			continue
		}
		for line in strings.split_lines(string(text), context.temp_allocator) {
			t := strings.trim_space(line)
			if strings.has_prefix(t, "#include") {
				name, _ := strings.replace_all(strings.trim(strings.trim_space(t[len("#include"):]), "\""), "\\", "/", context.temp_allocator)
				append(&included, strings.clone(strings.trim_left(name, "./")))
			}
		}
	}
	tops := make([dynamic]string)
	for p in paths {
		inside := false
		for inc in included {
			inside ||= strings.has_suffix(p, strings.concatenate({"/", inc}, context.temp_allocator))
		}
		if !inside {
			append(&tops, p)
		}
	}
	paths = tops
	counts := make([]int, len(spec.SFZ_OPCODES))
	files_using := make([]int, len(spec.SFZ_OPCODES))
	unknown := make(map[string]int)
	regions, broken := 0, 0
	for path in paths {
		// the file and what it includes, read from disk round by round
		texts := make(map[string]string, context.temp_allocator)
		text, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			fmt.eprintfln("%s: can't be read", path)
			broken += 1
			continue
		}
		s: spec.Sfz
		unreadable := make([dynamic]string, context.temp_allocator)
		for round in 0 ..< 16 {
			spec.sfz_read(&s, path, string(text), texts, context.temp_allocator)
			if len(s.missing) == 0 {
				break
			}
			added := false
			for m in s.missing {
				if m in texts {
					continue
				}
				t, e := os.read_entire_file(m, context.temp_allocator)
				texts[m] = e == nil ? string(t) : ""
				if e != nil {
					append(&unreadable, m)
				}
				added = true
			}
			if !added || round == 15 {
				break
			}
		}
		file_counts := make([]int, len(spec.SFZ_OPCODES), context.temp_allocator)
		spec.sfz_coverage(&s, file_counts)
		for c, i in file_counts {
			counts[i] += c
			files_using[i] += c > 0 ? 1 : 0
		}
		regions += len(s.regions)
		problems := make([dynamic]string, context.temp_allocator)
		for m in unreadable {
			append(&problems, fmt.tprintf("include %s missing", m))
		}
		for u in s.unknown {
			unknown[u.name] += 1
			append(&problems, fmt.tprintf("%s x%d (first %s:%d)", u.name, u.count, u.file, u.line))
		}
		if len(s.regions) == 0 {
			append(&problems, "no regions")
		}
		if len(problems) > 0 {
			fmt.printfln("%s: %s", path, strings.join(problems[:], "; ", context.temp_allocator))
		}
	}
	fmt.printfln("\n%d files, %d regions, %d unreadable", len(paths), regions, broken)
	Row :: struct {
		i, files: int,
	}
	rows := make([dynamic]Row)
	for f, i in files_using {
		if f > 0 {
			append(&rows, Row{i, f})
		}
	}
	slice.sort_by(rows[:], proc(a, b: Row) -> bool {return a.files > b.files || (a.files == b.files && a.i < b.i)})
	STATUS := [spec.Sfz_Status]string{.Warn = "warn", .Plays = "plays", .Compile = "compile", .Info = "info"}
	by_status: [spec.Sfz_Status]int
	fmt.printfln("\n%-28s %-8s %-8s %7s %8s", "opcode", "version", "odawg", "files", "regions")
	for r in rows {
		op := spec.SFZ_OPCODES[r.i]
		by_status[op.status] += 1
		fmt.printfln("%-28s %-8s %-8s %7d %8d", op.name, op.version, STATUS[op.status], r.files, counts[r.i])
	}
	fmt.printfln("\nopcodes used: %d (plays %d, compile %d, info %d, warn %d)", len(rows), by_status[.Plays], by_status[.Compile], by_status[.Info], by_status[.Warn])
	if len(unknown) > 0 {
		names := make([dynamic]string)
		for n in unknown {
			append(&names, n)
		}
		slice.sort(names[:])
		fmt.printfln("not in the SFZ reference (%d): %s", len(names), strings.join(names[:], ", "))
	}
	return true
}
