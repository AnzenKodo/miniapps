package keygen

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:image"
import "core:image/png"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import ma "vendor:miniaudio"

SAMPLE_RATE           :: 44100
ALPHA                 :: "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
BARS                  :: 32
SEEK_SAMPLES          :: 5 * SAMPLE_RATE
VOL_STEP              :: 0.05
DEFAULT_BOOKMARK_FILE :: "keygen-bookmark.txt"
COVER_SIZE            :: 16
COVER_PNG_SCALE       :: 32
COVER_PNG_SIZE        :: COVER_SIZE * COVER_PNG_SCALE

/* ---- Music tables ---- */
@(rodata)
HARMONY_TABLE := [8][4]u8{
	{0, 5, 2, 4}, // I  - vi  - iii - V
	{0, 4, 5, 3}, // I  - V   - vi  - IV  (pop/anthem)
	{0, 5, 3, 4}, // I  - vi  - IV  - V   (50s)
	{0, 6, 5, 6}, // i  - VII - VI  - VII (classic keygen / chiptune)
	{0, 3, 6, 4}, // i  - iv  - VII - V   (dramatic minor)
	{5, 3, 0, 4}, // vi - IV  - I   - V   (uplifting)
	{0, 2, 5, 3}, // i  - III - VI  - iv  (melodic)
	{0, 1, 6, 0}, // i  - II  - VII - i   (phrygian/dark)
}

@(rodata)
ARP_PATTERNS := [5][4]u8{
	{0, 1, 2, 1}, // up-down
	{0, 1, 2, 0}, // up
	{2, 1, 0, 1}, // down-up
	{0, 2, 1, 2}, // wide
	{0, 0, 1, 2}, // stutter
}

// 16-bit rhythm masks (bit 0 = row 0, bit 15 = row 15)
@(rodata)
BASS_MASKS := [5]u16{0x5555, 0xFFFF, 0x9249, 0x5455, 0x1111}
@(rodata)
KICK_MASKS := [5]u16{0x1111, 0x0541, 0x1511, 0x4105, 0x0909}
@(rodata)
SNARE_MASKS := [4]u16{0x1010, 0x1008, 0x9010, 0x1210}
@(rodata)
HAT_MASKS := [4]u16{0xAAAA, 0xFFFF, 0x5555, 0xEEEE}

// 4-section song arrangements (8 sections of 4 bars = 32 bars)
// Bitmask per section: bit 0 = bass, bit 1 = arp, bit 2 = lead, bit 3 = drums
@(rodata)
ARRANGEMENTS := [4][8]u8{
	{0x9, 0xB, 0xF, 0xF, 0x3, 0xB, 0xF, 0xF}, // Classic build -> drop -> breakdown -> climax
	{0xF, 0xF, 0xB, 0xF, 0x9, 0xF, 0xF, 0xB}, // Full energy intro -> strip back -> finale
	{0x2, 0xA, 0xB, 0xF, 0xF, 0x7, 0xF, 0xF}, // Arp intro -> drums in -> full -> drumless bridge
	{0x1, 0x9, 0xF, 0xF, 0xB, 0xF, 0xD, 0xF}, // Bass intro -> drums -> full -> lead solo
}

Scale_Type :: enum {
	Minor      = 0, // Aeolian
	Major      = 1, // Ionian
	Dorian     = 2, // Dorian
	Phrygian   = 3, // Phrygian
	Lydian     = 4, // Lydian
	Mixolydian = 5, // Mixolydian
	Locrian    = 6, // Locrian
}

@(rodata)
SCALES := [Scale_Type][7]u8{
	.Minor      = {0, 2, 3, 5, 7, 8, 10},
	.Major      = {0, 2, 4, 5, 7, 9, 11},
	.Dorian     = {0, 2, 3, 5, 7, 9, 10},
	.Phrygian   = {0, 1, 3, 5, 7, 8, 10},
	.Lydian     = {0, 2, 4, 6, 7, 9, 11},
	.Mixolydian = {0, 2, 4, 5, 7, 9, 10},
	.Locrian    = {0, 1, 3, 5, 6, 8, 10},
}

@(rodata)
NOTE_NAMES := [12]string{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}

Rng_State :: struct {
	s: u64,
}

Voice :: struct {
	ph, f, age, dec, amp: f64,
	vib_rate, vib_depth:  f64,
	type:                 u8, // 0 = square, 1 = 25% pulse, 2 = saw, 3 = triangle
}

Track_Info :: struct {
	input_seed:    u64,
	serial:        string,
	root:          u16,
	scale:         Scale_Type,
	bpm:           u16,
	total_samples: int,
	cover:         [COVER_SIZE][COVER_SIZE][3]u8,
}

Player :: struct {
	mutex:   sync.Mutex,
	samples: []i16,
	pos:     int,
	volume:  f64,
	playing: bool,
	ended:   bool,
}

/* ---- Serial & RNG ---- */
hash_split_mix_64 :: proc(x: u64) -> u64 {
	x := x + 0x9E3779B97F4A7C15
	x = (x ~ (x >> 30)) * 0xBF58476D1CE4E5B9
	x = (x ~ (x >> 27)) * 0x94D049BB133111EB
	return x ~ (x >> 31)
}

upper_from_char :: proc(c: u8) -> u8 {
	if c >= 'a' && c <= 'z' {
		return c - ('a' - 'A')
	}
	return c
}

seed_from_serial :: proc(s: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	n: u32 = 0
	valid := true
	alpha := ALPHA

	for i := 0; i < len(s) && valid; i += 1 {
		c := s[i]
		if c == '-' do continue

		upper := upper_from_char(c)
		pos: u32 = 0
		for ; pos < 32; pos += 1 {
			if alpha[pos] == upper do break
		}

		if pos < 32 {
			h = (h ~ u64(pos)) * 0x100000001b3
			n += 1
		} else {
			valid = false
		}
	}
	return hash_split_mix_64(h) if valid && n == 16 else 0
}

generate_serial :: proc(seed: u64, allocator := context.allocator) -> string {
	seed := seed
	alpha := ALPHA
	buf := make([]u8, 19, allocator)
	k := 0
	for i in 0..<16 {
		if i != 0 && i % 4 == 0 {
			buf[k] = '-'
			k += 1
		}
		seed = hash_split_mix_64(seed)
		buf[k] = alpha[seed & 31]
		k += 1
	}
	return string(buf)
}

fork_rng :: proc(seed: u64, label: u64) -> Rng_State {
	t := seed ~ (label * 0xD6E8FEB86659FD93)
	return Rng_State{s = hash_split_mix_64(t)}
}

rng_random_u32 :: proc(rng: ^Rng_State, max: u32) -> u32 {
	result := u32(hash_split_mix_64(rng.s) % u64(max))
	rng.s += 0x9E3779B97F4A7C15
	return result
}

/* ---- Pitch & Synthesis ---- */
semitone_from_scale_degree :: proc(scale: Scale_Type, degree: u8) -> u16 {
	return u16(12 * (degree / 7) + SCALES[scale][degree % 7])
}

hz_from_midi :: proc(midi: u16) -> f64 {
	return 440.0 * math.pow(2.0, f64(int(midi) - 69) / 12.0)
}

voice_trigger :: proc(voice: ^Voice, midi: u16, amp: f64, dec: f64) {
	voice.f   = hz_from_midi(midi)
	voice.age = 0
	voice.amp = amp
	voice.dec = dec
}

voice_tick :: proc(voice: ^Voice) -> f64 {
	if voice.amp <= 0 do return 0

	freq := voice.f
	if voice.vib_depth > 0.0 {
		freq *= 1.0 + voice.vib_depth * math.sin(2.0 * math.PI * voice.vib_rate * voice.age)
	}

	p := voice.ph
	voice.ph += freq / f64(SAMPLE_RATE)
	if voice.ph >= 1.0 do voice.ph -= 1.0

	w: f64 = 0.0
	switch voice.type {
	case 0: w = 1.0 if p < 0.5  else -1.0         // square
	case 1: w = 1.0 if p < 0.25 else -1.0         // 25% pulse
	case 2: w = 2.0 * p - 1.0                     // saw
	case 3: w = 4.0 * math.abs(p - 0.5) - 1.0     // triangle
	}

	e := math.exp(-voice.dec * voice.age)
	voice.age += 1.0 / f64(SAMPLE_RATE)
	return w * voice.amp * e
}

noise :: proc(rng: ^u32) -> f64 {
	rng^ ~= rng^ << 13
	rng^ ~= rng^ >> 17
	rng^ ~= rng^ << 5
	return f64(rng^) / 2147483648.0 - 1.0
}

/* ---- Motif Generator ---- */
generate_motif :: proc(rng: ^Rng_State, out_steps: ^[16]i8, density: u8) {
	deg: i8 = 7 + i8(rng_random_u32(rng, 5))
	for i in 0..<16 {
		// Bias toward landing on strong beats (0, 4, 8, 12)
		chance := u32(density) + 2 if i % 4 == 0 else u32(density)
		if rng_random_u32(rng, 10) < chance {
			deg += i8(rng_random_u32(rng, 5)) - 2
			if deg < 7  do deg = 7
			if deg > 16 do deg = 16
			out_steps[i] = deg
		} else {
			out_steps[i] = -1 // rest
		}
	}
}

/* ---- Track Generator ---- */
normalize_serial :: proc(raw: string, allocator := context.allocator) -> (string, bool) {
	alpha := ALPHA
	clean: [16]u8
	n := 0
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c == '-' do continue
		upper := upper_from_char(c)
		found := false
		for pos in 0..<32 {
			if alpha[pos] == upper {
				found = true
				break
			}
		}
		if !found || n >= 16 {
			return "", false
		}
		clean[n] = upper
		n += 1
	}
	if n != 16 {
		return "", false
	}

	buf := make([]u8, 19, allocator)
	k := 0
	for i in 0..<16 {
		if i != 0 && i % 4 == 0 {
			buf[k] = '-'
			k += 1
		}
		buf[k] = clean[i]
		k += 1
	}
	return string(buf), true
}

generate_track_from_serial :: proc(serial: string, input_seed: u64, allocator := context.allocator) -> (Track_Info, []i16) {
	noise_rng: u32 = 2463534242

	seed := seed_from_serial(serial)

	// One independent RNG stream per musical layer
	rng_key   := fork_rng(seed, 1)
	rng_chord := fork_rng(seed, 2)
	rng_bass  := fork_rng(seed, 3)
	rng_lead  := fork_rng(seed, 4)
	rng_drum  := fork_rng(seed, 5)

	// Global song identity
	scale       := Scale_Type(rng_random_u32(&rng_key, u32(len(SCALES))))
	root        := u16(43 + rng_random_u32(&rng_key, 12))      // G2..F#3
	bpm         := u16(100 + 5 * rng_random_u32(&rng_key, 13)) // 100..160 BPM
	harmony     := HARMONY_TABLE[rng_random_u32(&rng_chord, 8)]
	arrangement := ARRANGEMENTS[rng_random_u32(&rng_key, 4)]

	// Rhythm & arp identity
	bass_mask    := BASS_MASKS[rng_random_u32(&rng_bass, 5)]
	kick_mask    := KICK_MASKS[rng_random_u32(&rng_drum, 5)]
	snare_mask   := SNARE_MASKS[rng_random_u32(&rng_drum, 4)]
	hat_mask     := HAT_MASKS[rng_random_u32(&rng_drum, 4)]
	arp_pat      := ARP_PATTERNS[rng_random_u32(&rng_chord, 5)]
	arp_step_div := 1 + rng_random_u32(&rng_chord, 2) // 1 = 16ths, 2 = 8ths

	// Synth patches
	bass := Voice{type = u8(rng_random_u32(&rng_bass, 4))}
	arp  := Voice{type = u8(rng_random_u32(&rng_chord, 3))}
	lead: Voice
	lead.type      = u8(rng_random_u32(&rng_lead, 4))
	lead.vib_rate  = 5.0 + f64(rng_random_u32(&rng_lead, 4))
	lead.vib_depth = 0.008 if rng_random_u32(&rng_lead, 2) == 0 else 0.0

	bass_dec := 4.0 + f64(rng_random_u32(&rng_bass, 8))
	arp_dec  := 8.0 + f64(rng_random_u32(&rng_chord, 12))
	lead_dec := 3.0 + f64(rng_random_u32(&rng_lead, 7))

	// Pre-generate A and B lead motifs so the song has a memorable hook
	lead_density := u8(3 + rng_random_u32(&rng_lead, 4))
	motif_a: [16]i8
	motif_b: [16]i8
	generate_motif(&rng_lead, &motif_a, lead_density)
	generate_motif(&rng_lead, &motif_b, lead_density)

	rowlen: u32  = SAMPLE_RATE * 60 / (u32(bpm) * 4) // 16 rows per bar
	sample_count := BARS * 16 * int(rowlen)
	out          := make([]i16, sample_count, allocator)
	sample_pos   := 0

	kick_age: f64   = 99
	snare_age: f64  = 99
	hi_hat_age: f64 = 99
	kick_phase: f64 = 0

	for bar in u32(0)..<BARS {
		section_mask := arrangement[(bar / 4) % 8]
		bass_on  := (section_mask & 1) != 0
		arp_on   := (section_mask & 2) != 0
		lead_on  := (section_mask & 4) != 0
		drums_on := (section_mask & 8) != 0

		chord := harmony[bar % 4]
		triad := [3]u16{
			semitone_from_scale_degree(scale, chord),
			semitone_from_scale_degree(scale, chord + 2),
			semitone_from_scale_degree(scale, chord + 4),
		}

		// Alternate motifs: A, A, A, B
		active_motif := &motif_b if (bar % 4) == 3 else &motif_a

		for r in u32(0)..<16 {
			if bass_on && ((bass_mask >> r) & 1) != 0 {
				bass_root      := root + triad[0] - 12
				bass_octave_up := (r % 4 == 2) && (rng_random_u32(&rng_bass, 3) == 0)
				voice_trigger(&bass, bass_root + (12 if bass_octave_up else 0), 0.35, bass_dec)
			}

			if arp_on && (r % arp_step_div == 0) {
				arp_chord_tone := arp_pat[(r / arp_step_div) % 4]
				arp_midi       := root + 12 + triad[arp_chord_tone]
				voice_trigger(&arp, arp_midi, 0.14, arp_dec)
			}

			if lead_on && active_motif[r] >= 0 {
				// Shift motif slightly with the chord so it stays harmonic
				deg           := u8(active_motif[r]) + (chord % 3)
				lead_semitone := semitone_from_scale_degree(scale, deg)
				lead_midi     := root + 12 + lead_semitone
				voice_trigger(&lead, lead_midi, 0.22, lead_dec)
			}

			if drums_on {
				if ((kick_mask  >> r) & 1) != 0 { kick_age = 0; kick_phase = 0 }
				if ((snare_mask >> r) & 1) != 0 { snare_age  = 0 }
				if ((hat_mask   >> r) & 1) != 0 { hi_hat_age = 0 }
			}

			for _ in 0..<rowlen {
				s := voice_tick(&bass) + voice_tick(&arp) + voice_tick(&lead)
				kick_phase += (50.0 + 150.0 * math.exp(-30.0 * kick_age)) / f64(SAMPLE_RATE)
				s += math.sin(2.0 * math.PI * kick_phase) * math.exp(-8.0 * kick_age) * 0.6
				s += noise(&noise_rng) * math.exp(-18.0 * snare_age) * 0.25
				s += noise(&noise_rng) * math.exp(-60.0 * hi_hat_age) * 0.10

				kick_age   += 1.0 / f64(SAMPLE_RATE)
				snare_age  += 1.0 / f64(SAMPLE_RATE)
				hi_hat_age += 1.0 / f64(SAMPLE_RATE)

				out[sample_pos] = i16(math.tanh(s) * 30000.0)
				sample_pos += 1
			}
		}
	}

	info := Track_Info{
		input_seed    = input_seed,
		serial        = serial,
		root          = root,
		scale         = scale,
		bpm           = bpm,
		total_samples = sample_count,
		cover         = generate_cover(seed),
	}
	return info, out
}

generate_track :: proc(input_seed: u64, allocator := context.allocator) -> (Track_Info, []i16) {
	serial := generate_serial(input_seed, allocator)
	return generate_track_from_serial(serial, input_seed, allocator)
}

synthesize_samples :: proc(serial: string, allocator := context.allocator) -> []i16 {
	_, samples := generate_track_from_serial(serial, 0, allocator)
	return samples
}

/* ---- Audio Callback ---- */
audio_callback :: proc "c" (device: ^ma.device, output, _input: rawptr, frame_count: u32) {
	context = runtime.default_context()
	player := (^Player)(device.pUserData)
	out_buf := ([^]i16)(output)[:frame_count]

	sync.mutex_lock(&player.mutex)
	defer sync.mutex_unlock(&player.mutex)

	if !player.playing || len(player.samples) == 0 || player.pos >= len(player.samples) {
		for i in 0..<len(out_buf) {
			out_buf[i] = 0
		}
		if player.playing && len(player.samples) > 0 && player.pos >= len(player.samples) {
			player.ended = true
		}
		return
	}

	remaining := len(player.samples) - player.pos
	to_copy   := min(int(frame_count), remaining)
	vol       := player.volume
	for i in 0..<to_copy {
		sample := f64(player.samples[player.pos + i]) * vol
		out_buf[i] = i16(clamp(sample, -32768.0, 32767.0))
	}
	for i in to_copy..<len(out_buf) {
		out_buf[i] = 0
	}
	player.pos += to_copy
	if player.pos >= len(player.samples) {
		player.ended = true
	}
}

swap_track :: proc(player: ^Player, new_samples: []i16, start_playing: bool) {
	sync.mutex_lock(&player.mutex)
	old := player.samples
	player.samples = new_samples
	player.pos     = 0
	player.ended   = false
	if start_playing {
		player.playing = true
	}
	sync.mutex_unlock(&player.mutex)
	delete(old)
}

/* ---- Cover Art Generator ---- */
hsl_to_rgb :: proc(h, s, l: f64) -> [3]u8 {
	hue := math.mod(h, 360.0)
	if hue < 0 do hue += 360.0
	c := (1.0 - math.abs(2.0 * l - 1.0)) * s
	x := c * (1.0 - math.abs(math.mod(hue / 60.0, 2.0) - 1.0))
	m := l - c * 0.5
	r, g, b: f64
	switch {
	case hue < 60:  r, g, b = c, x, 0
	case hue < 120: r, g, b = x, c, 0
	case hue < 180: r, g, b = 0, c, x
	case hue < 240: r, g, b = 0, x, c
	case hue < 300: r, g, b = x, 0, c
	case:           r, g, b = c, 0, x
	}
	return {
		u8(clamp(math.round((r + m) * 255.0), 0.0, 255.0)),
		u8(clamp(math.round((g + m) * 255.0), 0.0, 255.0)),
		u8(clamp(math.round((b + m) * 255.0), 0.0, 255.0)),
	}
}

lerp_rgb :: proc(a, b: [3]u8, t: f64) -> [3]u8 {
	t := clamp(t, 0.0, 1.0)
	return {
		u8(clamp(math.round(f64(a[0]) + (f64(b[0]) - f64(a[0])) * t), 0.0, 255.0)),
		u8(clamp(math.round(f64(a[1]) + (f64(b[1]) - f64(a[1])) * t), 0.0, 255.0)),
		u8(clamp(math.round(f64(a[2]) + (f64(b[2]) - f64(a[2])) * t), 0.0, 255.0)),
	}
}

generate_cover :: proc(seed: u64) -> [COVER_SIZE][COVER_SIZE][3]u8 {
	// Independent RNG stream (label 6) so audio synthesis stays untouched
	rng := fork_rng(seed, 6)

	base_hue := f64(rng_random_u32(&rng, 360))
	offsets := [4]f64{120.0, 150.0, 180.0, 45.0}
	accent_hue := base_hue + offsets[rng_random_u32(&rng, 4)]
	mid_hue    := base_hue + 30.0 + f64(rng_random_u32(&rng, 60))

	bg_top := hsl_to_rgb(base_hue, 0.50, 0.08 + f64(rng_random_u32(&rng, 6)) * 0.01)
	bg_bot := hsl_to_rgb(base_hue + 25.0, 0.58, 0.16 + f64(rng_random_u32(&rng, 8)) * 0.01)
	primary := hsl_to_rgb(mid_hue, 0.85, 0.56)
	accent  := hsl_to_rgb(accent_hue, 0.92, 0.64)
	border  := lerp_rgb(bg_bot, primary, 0.45)

	pattern := rng_random_u32(&rng, 4)
	cover: [COVER_SIZE][COVER_SIZE][3]u8

	for y in 0..<COVER_SIZE {
		grad := f64(y) / f64(COVER_SIZE - 1)
		bg := lerp_rgb(bg_top, bg_bot, grad)
		for x in 0..<COVER_SIZE {
			cover[y][x] = bg
		}
	}

	switch pattern {
	case 0: // Vertically mirrored pixel identicon
		for y in 1..<COVER_SIZE-1 {
			t := f64(y) / f64(COVER_SIZE - 1)
			for x in 1..<COVER_SIZE/2 {
				v := rng_random_u32(&rng, 10)
				col: [3]u8
				if v < 3 {
					col = lerp_rgb(primary, accent, t * 0.5)
				} else if v < 5 {
					col = lerp_rgb(accent, primary, t * 0.4)
				} else {
					continue
				}
				cover[y][x] = col
				cover[y][COVER_SIZE - 1 - x] = col
			}
		}

	case 1: // Synthwave sun & horizon
		cx := f64(COVER_SIZE - 1) * 0.5
		cy := f64(COVER_SIZE) * 0.44
		radius := 4.8 + f64(rng_random_u32(&rng, 2))
		for y in 1..<COVER_SIZE-1 {
			for x in 1..<COVER_SIZE-1 {
				if y >= 10 {
					// Horizon grid bands
					if (y % 2 == 0) || ((x + y) % 4 == 0) {
						cover[y][x] = lerp_rgb(bg_bot, primary, f64(y - 9) / 6.0)
					}
					continue
				}
				dx := f64(x) - cx
				dy := f64(y) - cy
				dist := math.sqrt(dx * dx + dy * dy)
				if dist <= radius {
					if y >= 6 && y % 2 == 1 {
						continue // scanline cutout
					}
					cover[y][x] = lerp_rgb(accent, primary, f64(y) / 9.0)
				}
			}
		}

	case 2: // Concentric diamond chevrons
		phase := int(rng_random_u32(&rng, 4))
		cx := f64(COVER_SIZE - 1) * 0.5
		cy := f64(COVER_SIZE - 1) * 0.5
		for y in 1..<COVER_SIZE-1 {
			for x in 1..<COVER_SIZE-1 {
				d := int(math.round(math.abs(f64(x) - cx) + math.abs(f64(y) - cy)))
				band := (d + phase) % 4
				if band == 0 {
					cover[y][x] = accent
				} else if band == 1 {
					cover[y][x] = primary
				} else if band == 2 {
					cover[y][x] = lerp_rgb(bg_bot, primary, 0.35)
				}
			}
		}

	case 3: // 4-way kaleidoscopic mosaic
		for y in 1..<COVER_SIZE/2 {
			for x in 1..<COVER_SIZE/2 {
				v := rng_random_u32(&rng, 10)
				col: [3]u8
				if v < 3 {
					col = primary
				} else if v < 5 {
					col = accent
				} else if v == 5 {
					col = lerp_rgb(primary, accent, 0.5)
				} else {
					continue
				}
				mx := COVER_SIZE - 1 - x
				my := COVER_SIZE - 1 - y
				cover[y][x]   = col
				cover[y][mx]  = col
				cover[my][x]  = col
				cover[my][mx] = col
			}
		}
		// Bright center diamond
		cover[7][7], cover[7][8], cover[8][7], cover[8][8] = accent, accent, accent, accent
	}

	// Crisp 1-pixel album frame
	for i in 0..<COVER_SIZE {
		cover[0][i] = border
		cover[COVER_SIZE - 1][i] = border
		cover[i][0] = border
		cover[i][COVER_SIZE - 1] = border
	}

	return cover
}

encode_cover_png :: proc(cover: ^[COVER_SIZE][COVER_SIZE][3]u8, out: ^[dynamic]byte) -> bool {
	pixels := make([dynamic]byte, COVER_PNG_SIZE * COVER_PNG_SIZE * 3)
	defer delete(pixels)

	for y in 0..<COVER_PNG_SIZE {
		sy := y / COVER_PNG_SCALE
		for x in 0..<COVER_PNG_SIZE {
			sx := x / COVER_PNG_SCALE
			rgb := cover[sy][sx]
			idx := (y * COVER_PNG_SIZE + x) * 3
			pixels[idx + 0] = rgb[0]
			pixels[idx + 1] = rgb[1]
			pixels[idx + 2] = rgb[2]
		}
	}

	img := image.Image{
		width    = COVER_PNG_SIZE,
		height   = COVER_PNG_SIZE,
		channels = 3,
		depth    = 8,
		pixels   = pixels,
	}
	return png.save_to_buffer(out, &img) == nil
}

/* ---- Pure-Odin WAV + ID3v2.3 Writer ---- */
write_le_u16 :: proc(buf: []u8, v: u16) {
	buf[0] = u8(v & 0xFF)
	buf[1] = u8((v >> 8) & 0xFF)
}

write_le_u32 :: proc(buf: []u8, v: u32) {
	write_le_u16(buf[0:2], u16(v & 0xFFFF))
	write_le_u16(buf[2:4], u16(v >> 16))
}

write_be_u32 :: proc(buf: []u8, v: u32) {
	buf[0] = u8((v >> 24) & 0xFF)
	buf[1] = u8((v >> 16) & 0xFF)
	buf[2] = u8((v >> 8) & 0xFF)
	buf[3] = u8(v & 0xFF)
}

write_synchsafe_u32 :: proc(buf: []u8, v: u32) {
	buf[0] = u8((v >> 21) & 0x7F)
	buf[1] = u8((v >> 14) & 0x7F)
	buf[2] = u8((v >> 7) & 0x7F)
	buf[3] = u8(v & 0x7F)
}

append_id3_text_frame :: proc(out: ^[dynamic]u8, frame_id: string, text: string) {
	size := u32(1 + len(text))
	header: [10]u8
	copy(header[0:4], frame_id)
	write_be_u32(header[4:8], size)
	header[8] = 0
	header[9] = 0
	append(out, ..header[:])
	append(out, 0x00) // ISO-8859-1 encoding
	append(out, ..transmute([]u8)text)
}

append_id3_apic_frame :: proc(out: ^[dynamic]u8, png_data: []u8) {
	mime :: "image/png\x00"
	// payload: encoding (1) + mime (10) + picture_type=front_cover (1) + empty desc (1) + image bytes
	size := u32(1 + len(mime) + 1 + 1 + len(png_data))
	header: [10]u8
	copy(header[0:4], "APIC")
	write_be_u32(header[4:8], size)
	header[8] = 0
	header[9] = 0
	append(out, ..header[:])
	append(out, 0x00) // ISO-8859-1
	append(out, ..transmute([]u8)string(mime))
	append(out, 0x03) // Front cover
	append(out, 0x00) // Empty description terminator
	append(out, ..png_data)
}

build_id3v23 :: proc(title: string, artist: string, png_data: []u8) -> [dynamic]u8 {
	frames: [dynamic]u8
	defer delete(frames)
	append_id3_text_frame(&frames, "TIT2", title)
	append_id3_text_frame(&frames, "TPE1", artist)
	if len(png_data) > 0 {
		append_id3_apic_frame(&frames, png_data)
	}

	tag := make([dynamic]u8, 0, 10 + len(frames))
	header: [10]u8
	copy(header[0:3], "ID3")
	header[3] = 3 // ID3v2.3
	header[4] = 0
	header[5] = 0
	write_synchsafe_u32(header[6:10], u32(len(frames)))
	append(&tag, ..header[:])
	append(&tag, ..frames[:])
	return tag
}

write_all :: proc(f: ^os.File, data: []u8) -> os.Error {
	written := 0
	for written < len(data) {
		n, err := os.write(f, data[written:])
		if err != nil {
			return err
		}
		written += n
	}
	return nil
}

save_track_wav :: proc(serial: string, samples: []i16, cover: ^[COVER_SIZE][COVER_SIZE][3]u8, save_dir: string) -> (filename: string, ok: bool, err_msg: string) {
	base := fmt.tprintf("%s.wav", serial)
	if len(save_dir) > 0 && save_dir != "." {
		if !os.exists(save_dir) {
			if derr := os.make_directory_all(save_dir); derr != nil {
				return base, false, "mkdir failed"
			}
		}
		joined, jerr := filepath.join({save_dir, base}, context.temp_allocator)
		filename = base if jerr != nil else joined
	} else {
		filename = base
	}

	png_buf: [dynamic]byte
	defer delete(png_buf)
	_ = encode_cover_png(cover, &png_buf)

	id3 := build_id3v23(serial, "keygen", png_buf[:])
	defer delete(id3)

	pcm := mem.slice_to_bytes(samples)
	data_size := u32(len(pcm))
	id3_size  := u32(len(id3))
	id3_pad   := id3_size & 1

	// RIFF payload: "WAVE" (4) + fmt chunk (24) + data chunk (8 + data_size) + id3 chunk (8 + id3_size + pad)
	riff_size := 4 + 24 + (8 + data_size) + (8 + id3_size + id3_pad)

	header: [44]u8
	copy(header[0:4],     "RIFF")
	write_le_u32(header[4:8], riff_size)
	copy(header[8:16],    "WAVEfmt ")
	write_le_u32(header[16:20], 16)
	write_le_u16(header[20:22], 1) // PCM
	write_le_u16(header[22:24], 1) // mono
	write_le_u32(header[24:28], SAMPLE_RATE)
	write_le_u32(header[28:32], SAMPLE_RATE * 2)
	write_le_u16(header[32:34], 2)
	write_le_u16(header[34:36], 16)
	copy(header[36:40],   "data")
	write_le_u32(header[40:44], data_size)

	id3_hdr: [8]u8
	copy(id3_hdr[0:4], "id3 ")
	write_le_u32(id3_hdr[4:8], id3_size)

	f, oerr := os.open(filename, {.Write, .Create, .Trunc})
	if oerr != nil {
		return filename, false, "open failed"
	}
	defer os.close(f)

	if write_all(f, header[:]) != nil || write_all(f, pcm) != nil || write_all(f, id3_hdr[:]) != nil || write_all(f, id3[:]) != nil {
		return filename, false, "write failed"
	}
	if id3_pad != 0 {
		pad_byte := [1]u8{0}
		if write_all(f, pad_byte[:]) != nil {
			return filename, false, "write failed"
		}
	}
	return filename, true, ""
}

/* ---- Bookmarks & Help ---- */
bookmark_track :: proc(serial: string, path: string) -> (added: bool, err: os.Error) {
	if existing, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
		existing_str := string(existing)
		for line in strings.split_lines_iterator(&existing_str) {
			if strings.trim_space(line) == serial {
				return false, nil
			}
		}
	}

	f, oerr := os.open(path, {.Write, .Create, .Append})
	if oerr != nil {
		return false, oerr
	}
	defer os.close(f)

	entry := fmt.tprintf("%s\n", serial)
	_, werr := os.write(f, transmute([]u8)entry)
	if werr != nil {
		return false, werr
	}
	return true, nil
}

print_help :: proc() {
	fmt.println(`keygen - procedural chiptune CLI radio

Usage:
  keygen [OPTIONS] [SONG_ID]

Options:
  -b, --bookmark-file=<path>  File to append bookmarked song IDs to
                              (default: keygen-bookmark.txt)
  -s, --save-path=<dir>       Directory to save WAV files to
                              (default: current directory)
  -h, --help                  Show this help message and exit

Arguments:
  SONG_ID                     Play only the specified song ID (e.g. ABCD-EFGH-JKLM-NPQR)
                              Disables next [n] and previous [p] controls`)
}

/* ---- Terminal Width ---- */
foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

Winsize :: struct {
	ws_row:    c.ushort,
	ws_col:    c.ushort,
	ws_xpixel: c.ushort,
	ws_ypixel: c.ushort,
}

term_cols :: proc() -> int {
	ws: Winsize
	if ioctl(posix.STDOUT_FILENO, 0x5413, &ws) == 0 && ws.ws_col > 0 {
		return int(ws.ws_col)
	}
	return 0
}

/* ---- UI ---- */
render_status :: proc(info: ^Track_Info, track_num: int, pos: int, playing: bool, volume: f64, single_mode: bool, first_render: ^bool) {
	state := "[PLAY]" if playing else "[PAUS]"

	cur_sec := pos / SAMPLE_RATE
	tot_sec := info.total_samples / SAMPLE_RATE
	vol_pct := int(math.round(volume * 100.0))

	note := NOTE_NAMES[info.root % 12]
	oct  := int(info.root) / 12 - 1
	key_label := fmt.tprintf("%s%d", note, oct)
	defer free_all(context.temp_allocator)

	BAR_WIDTH :: 20
	filled := 0
	if info.total_samples > 0 {
		filled = (pos * BAR_WIDTH) / info.total_samples
		if filled > BAR_WIDTH do filled = BAR_WIDTH
	}

	bar: [BAR_WIDTH]u8
	for i in 0..<BAR_WIDTH {
		bar[i] = '#' if i < filled else '-'
	}

	rows: [COVER_SIZE / 2]string
	rows[0] = fmt.tprintf("%s #%-2d  %s", state, track_num, info.serial)
	rows[1] = fmt.tprintf("%-3s %-10s  %3d bpm  vol %3d%%", key_label, info.scale, info.bpm, vol_pct)
	rows[2] = fmt.tprintf("[%s] %02d:%02d/%02d:%02d", string(bar[:]), cur_sec / 60, cur_sec % 60, tot_sec / 60, tot_sec % 60)
	rows[5] = "[space] play/pause  [<-/->] seek  [r] restart" if single_mode else "[n] next  [p] previous  [space] play/pause  [<-/->] seek"
	rows[6] = "[+/-] volume  [s] save  [b] bookmark  [q] quit" if single_mode else "[r] restart  [+/-] volume  [s] save  [b] bookmark  [q] quit"

	cols := term_cols()
	right_max := 0
	if cols > COVER_SIZE + 3 {
		right_max = cols - 1 - (COVER_SIZE + 2)
	}

	if !first_render^ {
		fmt.print("\x1b[7A")
	}

	for row in 0..<(COVER_SIZE / 2) {
		fmt.print("\r\x1b[K")
		y_top := row * 2
		y_bot := y_top + 1
		for x in 0..<COVER_SIZE {
			t := info.cover[y_top][x]
			b := info.cover[y_bot][x]
			fmt.printf("\x1b[38;2;%d;%d;%d;48;2;%d;%d;%dm▀", t[0], t[1], t[2], b[0], b[1], b[2])
		}
		fmt.print("\x1b[0m")

		if len(rows[row]) > 0 {
			text := rows[row]
			if cols > 0 && right_max > 0 && len(text) > right_max {
				text = text[:right_max]
			}
			if cols == 0 || right_max > 0 {
				fmt.printf("  %s", text)
			}
		}
		if row < (COVER_SIZE / 2) - 1 {
			fmt.print("\n")
		}
	}
	first_render^ = false
}

log_above_ui :: proc(first_render: ^bool, format: string, args: ..any) {
	if !first_render^ {
		fmt.print("\x1b[7A\r\x1b[K")
	}
	fmt.printf(format, ..args)
	fmt.print("\n")
	first_render^ = true
}

/* ---- Main ---- */
main :: proc() {
	bookmark_file := DEFAULT_BOOKMARK_FILE
	save_path := "."
	song_arg := ""

	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		switch {
		case arg == "-h" || arg == "--help":
			print_help()
			return
		case arg == "-b" || arg == "--bookmark-file":
			if i + 1 >= len(os.args) {
				fmt.eprintfln("Error: '%s' requires a file path.", arg)
				os.exit(1)
			}
			i += 1
			bookmark_file = os.args[i]
		case strings.has_prefix(arg, "--bookmark-file="):
			bookmark_file = arg[len("--bookmark-file="):]
			if len(bookmark_file) == 0 {
				fmt.eprintln("Error: '--bookmark-file=' requires a non-empty file path.")
				os.exit(1)
			}
		case strings.has_prefix(arg, "-b="):
			bookmark_file = arg[len("-b="):]
			if len(bookmark_file) == 0 {
				fmt.eprintln("Error: '-b=' requires a non-empty file path.")
				os.exit(1)
			}
		case arg == "-s" || arg == "--save-path":
			if i + 1 >= len(os.args) {
				fmt.eprintfln("Error: '%s' requires a directory path.", arg)
				os.exit(1)
			}
			i += 1
			save_path = os.args[i]
		case strings.has_prefix(arg, "--save-path="):
			save_path = arg[len("--save-path="):]
			if len(save_path) == 0 {
				fmt.eprintln("Error: '--save-path=' requires a non-empty directory path.")
				os.exit(1)
			}
		case strings.has_prefix(arg, "-s="):
			save_path = arg[len("-s="):]
			if len(save_path) == 0 {
				fmt.eprintln("Error: '-s=' requires a non-empty directory path.")
				os.exit(1)
			}
		case strings.has_prefix(arg, "-"):
			fmt.eprintfln("Error: unknown option '%s'. Try --help.", arg)
			os.exit(1)
		case:
			if len(song_arg) > 0 {
				fmt.eprintfln("Error: unexpected extra argument '%s'. Try --help.", arg)
				os.exit(1)
			}
			song_arg = arg
		}
	}

	single_mode := len(song_arg) > 0

	history: [dynamic]Track_Info
	defer {
		for t in history {
			delete(t.serial)
		}
		delete(history)
	}

	first_info: Track_Info
	first_samples: []i16
	if single_mode {
		serial, ok := normalize_serial(song_arg)
		if !ok {
			fmt.eprintfln("Error: invalid song id '%s'. Expected 16 characters from %s.", song_arg, ALPHA)
			os.exit(1)
		}
		first_info, first_samples = generate_track_from_serial(serial, 0)
	} else {
		initial_seed := u64(u32(time.time_to_unix(time.now())))
		first_info, first_samples = generate_track(initial_seed)
	}
	append(&history, first_info)
	track_idx := 0

	player := Player{
		samples = first_samples,
		volume  = 1.0,
		playing = true,
	}
	defer delete(player.samples)

	config := ma.device_config_init(.playback)
	config.playback.format   = .s16
	config.playback.channels = 1
	config.sampleRate        = SAMPLE_RATE
	config.dataCallback      = audio_callback
	config.pUserData         = &player

	device: ma.device
	if res := ma.device_init(nil, &config, &device); res != .SUCCESS {
		fmt.eprintfln("Error: failed to initialize audio device: %s", ma.result_description(res))
		return
	}
	defer ma.device_uninit(&device)

	if res := ma.device_start(&device); res != .SUCCESS {
		fmt.eprintfln("Error: failed to start audio device: %s", ma.result_description(res))
		return
	}

	// Put terminal into non-canonical, no-echo mode so single keypresses work immediately
	is_tty := posix.isatty(posix.STDIN_FILENO)
	orig_termios: posix.termios
	if is_tty && posix.tcgetattr(posix.STDIN_FILENO, &orig_termios) == .OK {
		raw := orig_termios
		raw.c_lflag -= {.ICANON, .ECHO, .ISIG}
		raw.c_cc[.VMIN]  = 0
		raw.c_cc[.VTIME] = 0
		posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &raw)
	}
	defer if is_tty {
		posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &orig_termios)
	}

	advance_track :: proc(player: ^Player, history: ^[dynamic]Track_Info, track_idx: ^int) {
		if track_idx^ + 1 < len(history) {
			track_idx^ += 1
			samples := synthesize_samples(history[track_idx^].serial)
			swap_track(player, samples, true)
		} else {
			next_seed := hash_split_mix_64(history[len(history) - 1].input_seed + 0x9E3779B97F4A7C15)
			info, samples := generate_track(next_seed)
			append(history, info)
			track_idx^ = len(history) - 1
			swap_track(player, samples, true)
		}
	}

	running := true
	first_render := true
	pfd := posix.pollfd{
		fd     = posix.STDIN_FILENO,
		events = {.IN},
	}

	for running {
		sync.mutex_lock(&player.mutex)
		pos     := player.pos
		volume  := player.volume
		playing := player.playing
		ended   := player.ended
		sync.mutex_unlock(&player.mutex)

		if ended {
			if single_mode {
				sync.mutex_lock(&player.mutex)
				player.playing = false
				playing = false
				sync.mutex_unlock(&player.mutex)
			} else {
				advance_track(&player, &history, &track_idx)
				sync.mutex_lock(&player.mutex)
				pos     = player.pos
				volume  = player.volume
				playing = player.playing
				sync.mutex_unlock(&player.mutex)
			}
		}

		render_status(&history[track_idx], track_idx + 1, pos, playing, volume, single_mode, &first_render)

		if posix.poll(&pfd, 1, 50) > 0 && .IN in pfd.revents {
			ch: u8
			if posix.read(posix.STDIN_FILENO, &ch, 1) == 1 {
				switch ch {
				case 'n', 'N':
					if !single_mode {
						advance_track(&player, &history, &track_idx)
					}

				case 'p', 'P':
					if !single_mode {
						if track_idx > 0 {
							track_idx -= 1
							samples := synthesize_samples(history[track_idx].serial)
							swap_track(&player, samples, true)
						} else {
							sync.mutex_lock(&player.mutex)
							player.pos     = 0
							player.ended   = false
							player.playing = true
							sync.mutex_unlock(&player.mutex)
						}
					}

				case ' ':
					sync.mutex_lock(&player.mutex)
					if player.ended && !player.playing {
						player.pos   = 0
						player.ended = false
					}
					player.playing = !player.playing
					sync.mutex_unlock(&player.mutex)

				case 'r', 'R':
					sync.mutex_lock(&player.mutex)
					player.pos   = 0
					player.ended = false
					sync.mutex_unlock(&player.mutex)

				case 's', 'S':
					serial := history[track_idx].serial
					samples := synthesize_samples(serial)
					filename, ok, err_msg := save_track_wav(serial, samples, &history[track_idx].cover, save_path)
					if ok {
						log_above_ui(&first_render, "saved %s", filename)
					} else {
						log_above_ui(&first_render, "save error: %s", err_msg)
					}
					delete(samples)

				case 'b', 'B':
					serial := history[track_idx].serial
					added, berr := bookmark_track(serial, bookmark_file)
					if berr != nil {
						log_above_ui(&first_render, "bookmark error: %s", os.error_string(berr))
					} else if added {
						log_above_ui(&first_render, "bookmarked %s -> %s", serial, bookmark_file)
					} else {
						log_above_ui(&first_render, "already bookmarked %s", serial)
					}

				case '+', '=':
					sync.mutex_lock(&player.mutex)
					player.volume = clamp(player.volume + VOL_STEP, 0.0, 1.0)
					sync.mutex_unlock(&player.mutex)

				case '-', '_':
					sync.mutex_lock(&player.mutex)
					player.volume = clamp(player.volume - VOL_STEP, 0.0, 1.0)
					sync.mutex_unlock(&player.mutex)

				case 0x1b: // ESC sequence (arrow keys: \x1b[C right, \x1b[D left)
					seq: [2]u8
					if posix.poll(&pfd, 1, 10) > 0 && .IN in pfd.revents && posix.read(posix.STDIN_FILENO, &seq[0], 1) == 1 {
						if (seq[0] == '[' || seq[0] == 'O') && posix.poll(&pfd, 1, 10) > 0 && .IN in pfd.revents && posix.read(posix.STDIN_FILENO, &seq[1], 1) == 1 {
							switch seq[1] {
							case 'C': // right arrow -> seek forward
								sync.mutex_lock(&player.mutex)
								player.pos = min(player.pos + SEEK_SAMPLES, len(player.samples))
								if player.pos >= len(player.samples) {
									player.ended = true
								}
								sync.mutex_unlock(&player.mutex)
							case 'D': // left arrow -> seek backward
								sync.mutex_lock(&player.mutex)
								player.pos   = max(player.pos - SEEK_SAMPLES, 0)
								player.ended = false
								sync.mutex_unlock(&player.mutex)
							}
						}
					}

				case 'q', 'Q', 3: // 'q' or Ctrl+C
					running = false
				}
			}
		}
	}

	fmt.println()
}
