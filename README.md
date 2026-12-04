# odawg

<img src="art/logo.png" width="96" alt="odawg's mascot: a pixel-art dog in red headphones at a drum machine">

Sound for Odin, in Tone.js's vocabulary: songs described as data (sections
with tempo, style, energy and chords; parts playing patterns in them),
composed into notes on a tempo map, streamed in realtime from anywhere (or
exported across every core), and asked questions a picture can follow (when
a section starts, where the kicks are). Deterministic: the same spec and
seed give the same samples, whatever the block size.

Instruments are data: a row of nodes (oscillators, filters, envelopes,
noise, a slew, a comb, a sampler, a clip; a host registers its own kinds)
wired by name, with options (knobs) that set or scale its fields, or a
machine of pads, each such a row. Tone.js's synths are built-in rows;
examples/ writes out the TR-808 and TR-909 (machines/), a TB-303 (accent,
slide), voices built as a synth programmer would (instruments/synths.json:
a pad, pluck, lead, bass, reese, stab, brass, FM keys and bell, each with
its filter envelope, unison and velocity and key tracking; night_drive.json
plays them all), onimite's synth.lua voices (instruments/classic.json) and seven
styles (styles/: ambient, house, lofi, synthwave, chicago_house,
booty_house, acid_house) as files to copy. A `Sampler` plays
licence-checked sample sets downloaded on first use, or your own (a set
the song writes out, or an SFZ file's zones); a `Player` plays a clip.
Effects: Tone.js's, causal and
streaming (reverb, delays, chorus, compressor, true-peak limiter, EQ, ...),
and effects as data too: a row of nodes over what it is put on, on the
song's clock (instruments/effects.json: a phaser, a flanger, a tremolo, an
autopan, an autowah). A sibling
of ovg, o3d, oksl, oicut and ottis; onimite binds it for its videos. MIT
licensed. [API.md](API.md) is the design; [WORKFLOWS.md](WORKFLOWS.md) walks
through using it; [SOUND_DESIGN.md](SOUND_DESIGN.md) is how to build voices
by role and write songs that aren't the default one, with reference songs
across genres (funk, a jazz waltz, a 6/8 ballad, boom bap, a Dorian groove,
drum & bass).

It builds against oicut (its audio decoding and WAV header) and oplat (work/: the lanes its renders and loads run on, the caller's) checked out beside it:
`git clone -b v0.1.22 https://github.com/defnotmid/oicut ../oicut` and
`git clone -b v0.1.24 https://github.com/defnotmid/oplat ../oplat` (the tags CI builds against), with Odin dev-2026-12.

```sh
make build                                     # build/odawg
build/odawg timeline examples/explainer.json       # the form, the tracks, the findings
build/odawg render examples/explainer.json -o out/explainer.wav --master streaming --stems out/stems
build/odawg render examples/booty_house.json -o out/booty.wav --master streaming
build/odawg at examples/explainer.json drop@1m     # what plays there
build/odawg inspect examples/explainer.json        # render and check (peaks, clipping, silent parts, loudness)
build/odawg show examples/acid_house.json parts/acid   # a part's notes and its instrument's controls
build/odawg show instrument/MonoSynth              # a built-in row, to copy
make test
```

## Layout

Layers in directories, each importing only the ones above it in this list.
Every package is named `odawg_<directory>` (Odin wants package names unique
in a program, and a host links odawg with its own packages); code imports
them by their directory names (`import song "deps:odawg/song"`).

| package | what it holds |
| --- | --- |
| `base` | the rate, units, hashing and the seeded generator, `Span`, findings |
| `tempo` | Tone lengths (`"8n."`, `"2m"`, `"2:1:0"`), the tempo map (steps and ramps) |
| `theory` | notes, chords, keys, degrees, voice leading |
| `dsp` | signal primitives over slices: band-limited oscillators and unison, filters, envelopes, noise |
| `device` | the node kinds' registry and programs (graph.odin: a program's nodes run a chunk at a time for every voice playing it), the built-in kinds (nodes.odin), the compiler from a `Program_Desc` and the controls (compile.odin), `PARAM_TABLE` and `DEVICE_TABLE` for the effects (tables.odin), the Sampler, the sample Bank (chunks that never move; lent and viewed, not copied) |
| `analyze` | loudness (EBU R128), true peak, loudness range (onimite's, ported) |
| `assets` | the sample register (every set's source, pinned SHA-256, licence, credit), a song's own sets and SFZ files (sets.odin, sfz.odin; read from its folder or through the host's `Bank_Host`), declaring sets and loading only the zones a song's notes reach (downloaded on first use into the user data folder), decoding (through oicut's audio: WAV, FLAC, Ogg, MP3 and the rest) |
| `spec` | the spec's flat tables and the one table-driven reader (JSON, or a host's tables as json.Value); instrument rows read into a `Program_Desc` (instruments.odin; the built-in rows in tone_rows.json) |
| `song` | composing: the form, the arrangement (styles a song names, as files), transitions; the note table and the questions; a mix of songs and clips on one timeline (a host's video); the commands that edit it; the sample keys a song needs |
| `render` | the engine (a stream: voice pools, effect states, dormant tracks, the master), an export (the one stream, its nodes on every core, handed to a sink in order: a WAV written as it comes, memory), mastering to a target, WAV |
| `check` | the checks, as rows over what was measured of a render (`Measures`): measured whole (`findings_from_render`) or as it streams, chunk by chunk (`Measuring`, then `findings_from_measures`), the same either way |
| `tools/odawg` | the command line, its commands as rows |

The rules that keep it this way:

- **Kinds are rows, behaviour is a rule table.** A node kind is a registry
  row naming its fields and procs; an instrument is data over those kinds,
  never code; an effect is a `DEVICE_TABLE` row. A play pattern, a field
  kind of the reader, a transition, a check, a mastering target, a CLI
  command: each a row. Add a row, never a branch, and never a struct or
  parser per kind.
- **Flat tables, spans, indices.** The spec and the song are tables; records
  name their children by `Span` (first, count), never by pointer. Every note
  of a song is one `#soa` table sorted by track, with a time-order index.
- **`/` names**: `envelope/attack`, `drums/kick`, `sections/drop/bpm`.
- **Lanes fill one slab**: the owner sizes one slab, the caller's lanes fill
  disjoint slots, the owner sums them in table order; each lane has its own
  scratch arena.
- **Realtime and exact**: voices and effects keep their state in tables and
  process any block causally, so a preview's 800-sample frames, a scrub and
  an export are the same samples; a seek chases sounding notes and (exact)
  pre-rolls the effects' tails, which is what lets an export split by time.
- **No caches, nothing held that isn't asked for.** Music is computed;
  only generated assets (a downloaded sample set) are stored, and never
  committed. An export holds one stretch of the stream, never the song; a song's bank holds the zones its notes play, in 16-bit
  at their own channel count; a track between its sounds is dormant (no
  work); a voice slot is its device's state size.

## Roadmap

Shipped: SFZ instruments (v1 and the common v2, through their own sources and pins), the
spectrum table (one real FFT for the analysis and the tables), and song-wide automation
(every settable value a row, lanes over it).

Not built, in no order and without dates:

- the rest of SFZ v2 and ARIA's extensions, and CCs that move while a note plays
  (`*_dynamic`, an info finding: read when the note starts);
- PitchShift, and time-stretch keeping pitch, for clips;
- a song from a file (`from`: a recording's tempo and sections, or a saved project);
- a DAW app on the library: projects as files, ops with undo, its own audio output, a C
  ABI, plugin hosting.

## Mascot

`tools/mascot` draws the dog (32×32 pixel art, an SVG with switchable
layers and PNGs): `odin run tools/mascot -- art`. In `art/logo.svg` each
layer's colours are one traced path each, plus a hidden `silhouette` (the
whole dog as one outline, its holes kept) to morph, extrude or collide.
