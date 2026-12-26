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

RGB    :: [3]u8
Cover  :: [COVER_SIZE][COVER_SIZE]RGB
Serial :: [19]u8 // XXXX-XXXX-XXXX-XXXX

/* ---- Music tables ---- */
@(rodata) HARMONY_TABLE := [8][4]u8{
	{0, 5, 2, 4}, // I  - vi  - iii - V
	{0, 4, 5, 3}, // I  - V   - vi  - IV  (pop/anthem)
	{0, 5, 3, 4}, // I  - vi  - IV  - V   (50s)
	{0, 6, 5, 6}, // i  - VII - VI  - VII (classic keygen / chiptune)
	{0, 3, 6, 4}, // i  - iv  - VII - V   (dramatic minor)
	{5, 3, 0, 4}, // vi - IV  - I   - V   (uplifting)
	{0, 2, 5, 3}, // i  - III - VI  - iv  (melodic)
	{0, 1, 6, 0}, // i  - II  - VII - i   (phrygian/dark)
}

@(rodata) ARP_PATTERNS := [5][4]u8{
	{0, 1, 2, 1}, // up-down
	{0, 1, 2, 0}, // up
	{2, 1, 0, 1}, // down-up
	{0, 2, 1, 2}, // wide
	{0, 0, 1, 2}, // stutter
}

// 16-bit rhythm masks (bit 0 = row 0, bit 15 = row 15)
@(rodata) BASS_MASKS  := [5]u16{0x5555, 0xFFFF, 0x9249, 0x5455, 0x1111}
@(rodata) KICK_MASKS  := [5]u16{0x1111, 0x0541, 0x1511, 0x4105, 0x0909}
@(rodata) SNARE_MASKS := [4]u16{0x1010, 0x1008, 0x9010, 0x1210}
@(rodata) HAT_MASKS   := [4]u16{0xAAAA, 0xFFFF, 0x5555, 0xEEEE}

// 8 sections of 4 bars = 32 bars (bit 0 = bass, 1 = arp, 2 = lead, 3 = drums)
@(rodata) ARRANGEMENTS := [4][8]u8{
	{0x9, 0xB, 0xF, 0xF, 0x3, 0xB, 0xF, 0xF},
	{0xF, 0xF, 0xB, 0xF, 0x9, 0xF, 0xF, 0xB},
	{0x2, 0xA, 0xB, 0xF, 0xF, 0x7, 0xF, 0xF},
	{0x1, 0x9, 0xF, 0xF, 0xB, 0xF, 0xD, 0xF},
}

Scale_Type :: enum {
	Minor,
	Major,
	Dorian,
	Phrygian,
	Lydian,
	Mixolydian,
	Locrian,
}

@(rodata) SCALES := [Scale_Type][7]u8{
	.Minor      = {0, 2, 3, 5, 7, 8, 10},
	.Major      = {0, 2, 4, 5, 7, 9, 11},
	.Dorian     = {0, 2, 3, 5, 7, 9, 10},
	.Phrygian   = {0, 1, 3, 5, 7, 8, 10},
	.Lydian     = {0, 2, 4, 6, 7, 9, 11},
	.Mixolydian = {0, 2, 4, 5, 7, 9, 10},
	.Locrian    = {0, 1, 3, 5, 6, 8, 10},
}

@(rodata) NOTE_NAMES := [12]string{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}

Rng :: distinct u64

Voice :: struct {
	ph, f, age, dec, amp: f64,
	vib_rate, vib_depth:  f64,
	type:                 u8, // 0 = square, 1 = 25% pulse, 2 = saw, 3 = triangle
}

Track :: struct {
	input_seed:    u64,
	seed:          u64,
	serial:        Serial,
	root:          u16,
	scale:         Scale_Type,
	bpm:           u16,
	total_samples: int,
	cover:         Cover,
}

Player :: struct {
	mutex:   sync.Mutex,
	samples: []i16,
	pos:     int,
	volume:  f64,
	playing: bool,
	ended:   bool,
}

Options :: struct {
	bookmark_file: string,
	save_path:     string,
	song_id:       string,
	show_help:     bool,
}

/* ---- Serial & RNG ---- */
splitmix64 :: proc(x: u64) -> u64 {
	x := x + 0x9E3779B97F4A7C15
	x = (x ~ (x >> 30)) * 0xBF58476D1CE4E5B9
	x = (x ~ (x >> 27)) * 0x94D049BB133111EB
	return x ~ (x >> 31)
}

fork_rng :: proc(seed, label: u64) -> Rng {
	return Rng(splitmix64(seed ~ (label * 0xD6E8FEB86659FD93)))
}

rng_u32 :: proc(rng: ^Rng, max: u32) -> u32 {
	res := u32(splitmix64(u64(rng^)) % u64(max))
	rng^ = Rng(u64(rng^) + 0x9E3779B97F4A7C15)
	return res
}

generate_serial :: proc(seed: u64) -> Serial {
	seed := seed
	alpha := ALPHA
	out: Serial
	k := 0
	for i in 0..<16 {
		if i != 0 && i % 4 == 0 {
			out[k] = '-'
			k += 1
		}
		seed = splitmix64(seed)
		out[k] = alpha[seed & 31]
		k += 1
	}
	return out
}

parse_serial :: proc(raw: string) -> (serial: Serial, seed: u64, ok: bool) {
	alpha := ALPHA
	h: u64 = 0xcbf29ce484222325
	n, k := 0, 0
	for i in 0..<len(raw) {
		c := raw[i]
		if c == '-' do continue
		if c >= 'a' && c <= 'z' do c -= 'a' - 'A'

		pos := strings.index_byte(alpha, c)
		if pos < 0 || n >= 16 do return {}, 0, false

		if n != 0 && n % 4 == 0 {
			serial[k] = '-'
			k += 1
		}
		serial[k] = c
		k += 1
		h = (h ~ u64(pos)) * 0x100000001b3
		n += 1
	}
	if n != 16 do return {}, 0, false
	return serial, splitmix64(h), true
}

/* ---- Synthesis ---- */
scale_semitone :: proc(scale: Scale_Type, degree: u8) -> u16 {
	return u16(12 * (degree / 7) + SCALES[scale][degree % 7])
}

voice_trigger :: proc(v: ^Voice, midi: u16, amp, dec: f64) {
	v.f   = 440.0 * math.pow(2.0, f64(int(midi) - 69) / 12.0)
	v.age = 0
	v.amp = amp
	v.dec = dec
}

voice_tick :: proc(v: ^Voice) -> f64 {
	if v.amp <= 0 do return 0

	freq := v.f
	if v.vib_depth > 0 {
		freq *= 1.0 + v.vib_depth * math.sin(2.0 * math.PI * v.vib_rate * v.age)
	}

	p := v.ph
	v.ph += freq / SAMPLE_RATE
	if v.ph >= 1.0 do v.ph -= 1.0

	w: f64
	switch v.type {
	case 0: w = 1.0 if p < 0.5  else -1.0
	case 1: w = 1.0 if p < 0.25 else -1.0
	case 2: w = 2.0 * p - 1.0
	case 3: w = 4.0 * math.abs(p - 0.5) - 1.0
	}

	e := math.exp(-v.dec * v.age)
	v.age += 1.0 / SAMPLE_RATE
	return w * v.amp * e
}

noise :: proc(rng: ^u32) -> f64 {
	rng^ ~= rng^ << 13
	rng^ ~= rng^ >> 17
	rng^ ~= rng^ << 5
	return f64(rng^) / 2147483648.0 - 1.0
}

generate_motif :: proc(rng: ^Rng, out: ^[16]i8, density: u8) {
	deg := i8(7 + rng_u32(rng, 5))
	for i in 0..<16 {
		chance := u32(density) + 2 if i % 4 == 0 else u32(density)
		if rng_u32(rng, 10) < chance {
			deg = clamp(deg + i8(rng_u32(rng, 5)) - 2, 7, 16)
			out[i] = deg
		} else {
			out[i] = -1
		}
	}
}

build_track :: proc(serial: Serial, seed, input_seed: u64, allocator := context.allocator) -> (Track, []i16) {
	noise_rng: u32 = 2463534242

	rng_key   := fork_rng(seed, 1)
	rng_chord := fork_rng(seed, 2)
	rng_bass  := fork_rng(seed, 3)
	rng_lead  := fork_rng(seed, 4)
	rng_drum  := fork_rng(seed, 5)

	scale       := Scale_Type(rng_u32(&rng_key, u32(len(SCALES))))
	root        := u16(43 + rng_u32(&rng_key, 12))      // G2..F#3
	bpm         := u16(100 + 5 * rng_u32(&rng_key, 13)) // 100..160 BPM
	harmony     := HARMONY_TABLE[rng_u32(&rng_chord, 8)]
	arrangement := ARRANGEMENTS[rng_u32(&rng_key, 4)]

	bass_mask    := BASS_MASKS[rng_u32(&rng_bass, 5)]
	kick_mask    := KICK_MASKS[rng_u32(&rng_drum, 5)]
	snare_mask   := SNARE_MASKS[rng_u32(&rng_drum, 4)]
	hat_mask     := HAT_MASKS[rng_u32(&rng_drum, 4)]
	arp_pat      := ARP_PATTERNS[rng_u32(&rng_chord, 5)]
	arp_step_div := 1 + rng_u32(&rng_chord, 2) // 1 = 16ths, 2 = 8ths

	bass := Voice{type = u8(rng_u32(&rng_bass, 4))}
	arp  := Voice{type = u8(rng_u32(&rng_chord, 3))}
	lead: Voice
	lead.type      = u8(rng_u32(&rng_lead, 4))
	lead.vib_rate  = 5.0 + f64(rng_u32(&rng_lead, 4))
	lead.vib_depth = 0.008 if rng_u32(&rng_lead, 2) == 0 else 0.0

	bass_dec := 4.0 + f64(rng_u32(&rng_bass, 8))
	arp_dec  := 8.0 + f64(rng_u32(&rng_chord, 12))
	lead_dec := 3.0 + f64(rng_u32(&rng_lead, 7))

	lead_density := u8(3 + rng_u32(&rng_lead, 4))
	motif_a, motif_b: [16]i8
	generate_motif(&rng_lead, &motif_a, lead_density)
	generate_motif(&rng_lead, &motif_b, lead_density)

	rowlen       := SAMPLE_RATE * 60 / (u32(bpm) * 4)
	sample_count := BARS * 16 * int(rowlen)
	out          := make([]i16, sample_count, allocator)
	sample_pos   := 0

	kick_age, snare_age, hat_age: f64 = 99, 99, 99
	kick_phase: f64 = 0

	for bar in u32(0)..<BARS {
		mask := arrangement[(bar / 4) % 8]
		bass_on  := (mask & 1) != 0
		arp_on   := (mask & 2) != 0
		lead_on  := (mask & 4) != 0
		drums_on := (mask & 8) != 0

		chord := harmony[bar % 4]
		triad := [3]u16{
			scale_semitone(scale, chord),
			scale_semitone(scale, chord + 2),
			scale_semitone(scale, chord + 4),
		}
		motif := &motif_b if (bar % 4) == 3 else &motif_a

		for r in u32(0)..<16 {
			if bass_on && ((bass_mask >> r) & 1) != 0 {
				up := (r % 4 == 2) && (rng_u32(&rng_bass, 3) == 0)
				voice_trigger(&bass, root + triad[0] - 12 + (12 if up else 0), 0.35, bass_dec)
			}
			if arp_on && (r % arp_step_div == 0) {
				voice_trigger(&arp, root + 12 + triad[arp_pat[(r / arp_step_div) % 4]], 0.14, arp_dec)
			}
			if lead_on && motif[r] >= 0 {
				voice_trigger(&lead, root + 12 + scale_semitone(scale, u8(motif[r]) + (chord % 3)), 0.22, lead_dec)
			}
			if drums_on {
				if ((kick_mask  >> r) & 1) != 0 { kick_age = 0; kick_phase = 0 }
				if ((snare_mask >> r) & 1) != 0 do snare_age = 0
				if ((hat_mask   >> r) & 1) != 0 do hat_age   = 0
			}

			for _ in 0..<rowlen {
				s := voice_tick(&bass) + voice_tick(&arp) + voice_tick(&lead)
				kick_phase += (50.0 + 150.0 * math.exp(-30.0 * kick_age)) / SAMPLE_RATE
				s += math.sin(2.0 * math.PI * kick_phase) * math.exp(-8.0 * kick_age) * 0.6
				s += noise(&noise_rng) * math.exp(-18.0 * snare_age) * 0.25
				s += noise(&noise_rng) * math.exp(-60.0 * hat_age) * 0.10

				kick_age  += 1.0 / SAMPLE_RATE
				snare_age += 1.0 / SAMPLE_RATE
				hat_age   += 1.0 / SAMPLE_RATE

				out[sample_pos] = i16(math.tanh(s) * 30000.0)
				sample_pos += 1
			}
		}
	}

	track := Track{
		input_seed    = input_seed,
		seed          = seed,
		serial        = serial,
		root          = root,
		scale         = scale,
		bpm           = bpm,
		total_samples = sample_count,
		cover         = generate_cover(seed),
	}
	return track, out
}

generate_track :: proc(input_seed: u64) -> (Track, []i16) {
	serial := generate_serial(input_seed)
	_, seed, _ := parse_serial(string(serial[:]))
	return build_track(serial, seed, input_seed)
}

/* ---- Cover Art ---- */
to_u8 :: proc(x: f64) -> u8 {
	return u8(clamp(math.round(x), 0, 255))
}

hsl_to_rgb :: proc(h, s, l: f64) -> RGB {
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
	return {to_u8((r + m) * 255), to_u8((g + m) * 255), to_u8((b + m) * 255)}
}

lerp_rgb :: proc(a, b: RGB, t: f64) -> RGB {
	t := clamp(t, 0.0, 1.0)
	return {
		to_u8(f64(a[0]) + (f64(b[0]) - f64(a[0])) * t),
		to_u8(f64(a[1]) + (f64(b[1]) - f64(a[1])) * t),
		to_u8(f64(a[2]) + (f64(b[2]) - f64(a[2])) * t),
	}
}

generate_cover :: proc(seed: u64) -> Cover {
	rng := fork_rng(seed, 6) // independent from audio streams 1..5

	base_hue := f64(rng_u32(&rng, 360))
	offsets  := [4]f64{120, 150, 180, 45}
	accent_h := base_hue + offsets[rng_u32(&rng, 4)]
	mid_h    := base_hue + 30 + f64(rng_u32(&rng, 60))

	bg_top  := hsl_to_rgb(base_hue, 0.50, 0.08 + f64(rng_u32(&rng, 6)) * 0.01)
	bg_bot  := hsl_to_rgb(base_hue + 25, 0.58, 0.16 + f64(rng_u32(&rng, 8)) * 0.01)
	primary := hsl_to_rgb(mid_h, 0.85, 0.56)
	accent  := hsl_to_rgb(accent_h, 0.92, 0.64)
	border  := lerp_rgb(bg_bot, primary, 0.45)
	pattern := rng_u32(&rng, 4)

	cover: Cover
	for y in 0..<COVER_SIZE {
		bg := lerp_rgb(bg_top, bg_bot, f64(y) / f64(COVER_SIZE - 1))
		for x in 0..<COVER_SIZE {
			cover[y][x] = bg
		}
	}

	switch pattern {
	case 0: // Vertically mirrored identicon
		for y in 1..<COVER_SIZE-1 {
			t := f64(y) / f64(COVER_SIZE - 1)
			for x in 1..<COVER_SIZE/2 {
				v := rng_u32(&rng, 10)
				if v >= 5 do continue
				col := lerp_rgb(primary, accent, t * 0.5) if v < 3 else lerp_rgb(accent, primary, t * 0.4)
				cover[y][x] = col
				cover[y][COVER_SIZE - 1 - x] = col
			}
		}

	case 1: // Synthwave sun & horizon
		c := f64(COVER_SIZE - 1) * 0.5
		cy := f64(COVER_SIZE) * 0.44
		radius := 4.8 + f64(rng_u32(&rng, 2))
		for y in 1..<COVER_SIZE-1 {
			for x in 1..<COVER_SIZE-1 {
				if y >= 10 {
					if y % 2 == 0 || (x + y) % 4 == 0 {
						cover[y][x] = lerp_rgb(bg_bot, primary, f64(y - 9) / 6.0)
					}
				} else if math.sqrt((f64(x) - c) * (f64(x) - c) + (f64(y) - cy) * (f64(y) - cy)) <= radius && !(y >= 6 && y % 2 == 1) {
					cover[y][x] = lerp_rgb(accent, primary, f64(y) / 9.0)
				}
			}
		}

	case 2: // Concentric diamond chevrons
		phase := int(rng_u32(&rng, 4))
		c := f64(COVER_SIZE - 1) * 0.5
		for y in 1..<COVER_SIZE-1 {
			for x in 1..<COVER_SIZE-1 {
				band := (int(math.round(math.abs(f64(x) - c) + math.abs(f64(y) - c))) + phase) % 4
				switch band {
				case 0: cover[y][x] = accent
				case 1: cover[y][x] = primary
				case 2: cover[y][x] = lerp_rgb(bg_bot, primary, 0.35)
				}
			}
		}

	case 3: // 4-way kaleidoscope
		for y in 1..<COVER_SIZE/2 {
			for x in 1..<COVER_SIZE/2 {
				v := rng_u32(&rng, 10)
				col: RGB
				switch {
				case v < 3:  col = primary
				case v < 5:  col = accent
				case v == 5: col = lerp_rgb(primary, accent, 0.5)
				case:        continue
				}
				mx, my := COVER_SIZE - 1 - x, COVER_SIZE - 1 - y
				cover[y][x], cover[y][mx], cover[my][x], cover[my][mx] = col, col, col, col
			}
		}
		cover[7][7], cover[7][8], cover[8][7], cover[8][8] = accent, accent, accent, accent
	}

	for i in 0..<COVER_SIZE {
		cover[0][i], cover[COVER_SIZE - 1][i], cover[i][0], cover[i][COVER_SIZE - 1] = border, border, border, border
	}
	return cover
}

encode_cover_png :: proc(cover: ^Cover, out: ^[dynamic]byte) -> bool {
	pixels := make([dynamic]byte, COVER_PNG_SIZE * COVER_PNG_SIZE * 3)
	defer delete(pixels)
	for y in 0..<COVER_PNG_SIZE {
		for x in 0..<COVER_PNG_SIZE {
			rgb := cover[y / COVER_PNG_SCALE][x / COVER_PNG_SCALE]
			idx := (y * COVER_PNG_SIZE + x) * 3
			pixels[idx], pixels[idx + 1], pixels[idx + 2] = rgb[0], rgb[1], rgb[2]
		}
	}
	img := image.Image{width = COVER_PNG_SIZE, height = COVER_PNG_SIZE, channels = 3, depth = 8, pixels = pixels}
	return png.save_to_buffer(out, &img) == nil
}

/* ---- Pure-Odin WAV + ID3v2.3 Writer ---- */
Wav_Header :: struct #packed {
	riff:        [4]u8,
	riff_size:   u32le,
	wave_fmt:    [8]u8,
	fmt_size:    u32le,
	audio_fmt:   u16le,
	channels:    u16le,
	sample_rate: u32le,
	byte_rate:   u32le,
	block_align: u16le,
	bits:        u16le,
	data_id:     [4]u8,
	data_size:   u32le,
}

Id3_Header :: struct #packed {
	id:      [3]u8,
	version: [2]u8,
	flags:   u8,
	size:    [4]u8,
}

Id3_Frame_Header :: struct #packed {
	id:    [4]u8,
	size:  u32be,
	flags: u16be,
}

append_id3_frame :: proc(out: ^[dynamic]u8, id: [4]u8, parts: ..[]u8) {
	total := 0
	for p in parts do total += len(p)
	hdr := Id3_Frame_Header{id = id, size = u32be(total)}
	append(out, ..mem.ptr_to_bytes(&hdr))
	for p in parts do append(out, ..p)
}

build_id3v23 :: proc(title, artist: string, png_data: []u8) -> [dynamic]u8 {
	frames: [dynamic]u8
	defer delete(frames)

	zero := [1]u8{0}
	append_id3_frame(&frames, {'T', 'I', 'T', '2'}, zero[:], transmute([]u8)title)
	append_id3_frame(&frames, {'T', 'P', 'E', '1'}, zero[:], transmute([]u8)artist)
	if len(png_data) > 0 {
		apic_prefix :: [13]u8{0, 'i', 'm', 'a', 'g', 'e', '/', 'p', 'n', 'g', 0, 3, 0}
		prefix := apic_prefix
		append_id3_frame(&frames, {'A', 'P', 'I', 'C'}, prefix[:], png_data)
	}

	n := u32(len(frames))
	hdr := Id3_Header{
		id      = {'I', 'D', '3'},
		version = {3, 0},
		size    = {u8((n >> 21) & 0x7F), u8((n >> 14) & 0x7F), u8((n >> 7) & 0x7F), u8(n & 0x7F)},
	}
	tag := make([dynamic]u8, 0, size_of(hdr) + len(frames))
	append(&tag, ..mem.ptr_to_bytes(&hdr))
	append(&tag, ..frames[:])
	return tag
}

write_all :: proc(f: ^os.File, data: []u8) -> os.Error {
	for written := 0; written < len(data); {
		n, err := os.write(f, data[written:])
		if err != nil do return err
		written += n
	}
	return nil
}

save_track_wav :: proc(track: ^Track, samples: []i16, save_dir: string) -> (filename: string, err_msg: string) {
	serial := string(track.serial[:])
	base := fmt.tprintf("%s.wav", serial)
	filename = base
	if len(save_dir) > 0 && save_dir != "." {
		if !os.exists(save_dir) {
			if os.make_directory_all(save_dir) != nil do return base, "mkdir failed"
		}
		if joined, jerr := filepath.join({save_dir, base}, context.temp_allocator); jerr == nil {
			filename = joined
		}
	}

	png_buf: [dynamic]byte
	defer delete(png_buf)
	_ = encode_cover_png(&track.cover, &png_buf)

	id3 := build_id3v23(serial, "keygen", png_buf[:])
	defer delete(id3)

	pcm := mem.slice_to_bytes(samples)
	data_size := u32(len(pcm))
	id3_size  := u32(len(id3))
	pad       := id3_size & 1

	wav := Wav_Header{
		riff        = {'R', 'I', 'F', 'F'},
		riff_size   = u32le(4 + 24 + (8 + data_size) + (8 + id3_size + pad)),
		wave_fmt    = {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '},
		fmt_size    = 16,
		audio_fmt   = 1,
		channels    = 1,
		sample_rate = SAMPLE_RATE,
		byte_rate   = SAMPLE_RATE * 2,
		block_align = 2,
		bits        = 16,
		data_id     = {'d', 'a', 't', 'a'},
		data_size   = u32le(data_size),
	}
	id3_chunk := struct #packed { id: [4]u8, size: u32le }{{'i', 'd', '3', ' '}, u32le(id3_size)}

	f, oerr := os.open(filename, {.Write, .Create, .Trunc})
	if oerr != nil do return filename, "open failed"
	defer os.close(f)

	zero := [1]u8{0}
	if write_all(f, mem.ptr_to_bytes(&wav)) != nil ||
	   write_all(f, pcm) != nil ||
	   write_all(f, mem.ptr_to_bytes(&id3_chunk)) != nil ||
	   write_all(f, id3[:]) != nil ||
	   (pad != 0 && write_all(f, zero[:]) != nil) {
		return filename, "write failed"
	}
	return filename, ""
}

/* ---- Audio Callback ---- */
audio_callback :: proc "c" (device: ^ma.device, output, _input: rawptr, frame_count: u32) {
	context = runtime.default_context()
	player := (^Player)(device.pUserData)
	out_buf := ([^]i16)(output)[:frame_count]

	sync.mutex_lock(&player.mutex)
	defer sync.mutex_unlock(&player.mutex)

	if !player.playing || len(player.samples) == 0 || player.pos >= len(player.samples) {
		mem.zero_slice(out_buf)
		if player.playing && len(player.samples) > 0 && player.pos >= len(player.samples) {
			player.ended = true
		}
		return
	}

	to_copy := min(int(frame_count), len(player.samples) - player.pos)
	for i in 0..<to_copy {
		out_buf[i] = i16(clamp(f64(player.samples[player.pos + i]) * player.volume, -32768.0, 32767.0))
	}
	mem.zero_slice(out_buf[to_copy:])
	player.pos += to_copy
	if player.pos >= len(player.samples) {
		player.ended = true
	}
}

swap_track :: proc(player: ^Player, new_samples: []i16) {
	sync.mutex_lock(&player.mutex)
	old := player.samples
	player.samples, player.pos, player.ended, player.playing = new_samples, 0, false, true
	sync.mutex_unlock(&player.mutex)
	delete(old)
}

/* ---- Bookmarks & CLI ---- */
bookmark_track :: proc(serial, path: string) -> (added: bool, err: os.Error) {
	if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			if strings.trim_space(line) == serial do return false, nil
		}
	}
	f, oerr := os.open(path, {.Write, .Create, .Append})
	if oerr != nil do return false, oerr
	defer os.close(f)

	entry := fmt.tprintf("%s\n", serial)
	return true, write_all(f, transmute([]u8)entry)
}

parse_value_flag :: proc(args: []string, i: ^int, short, long: string) -> (val: string, matched: bool) {
	arg := args[i^]
	if arg == short || arg == long {
		if i^ + 1 >= len(args) {
			fmt.eprintfln("Error: '%s' requires a value.", arg)
			os.exit(1)
		}
		i^ += 1
		return args[i^], true
	}
	for prefix in ([2]string{fmt.tprintf("%s=", short), fmt.tprintf("%s=", long)}) {
		if strings.has_prefix(arg, prefix) {
			v := arg[len(prefix):]
			if len(v) == 0 {
				fmt.eprintfln("Error: '%s' requires a non-empty value.", prefix)
				os.exit(1)
			}
			return v, true
		}
	}
	return "", false
}

parse_args :: proc(args: []string) -> Options {
	opts := Options{bookmark_file = DEFAULT_BOOKMARK_FILE, save_path = "."}
	defer free_all(context.temp_allocator)

	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts
		}
		if v, ok := parse_value_flag(args, &i, "-b", "--bookmark-file"); ok {
			opts.bookmark_file = v
		} else if v, ok := parse_value_flag(args, &i, "-s", "--save-path"); ok {
			opts.save_path = v
		} else if strings.has_prefix(arg, "-") {
			fmt.eprintfln("Error: unknown option '%s'. Try --help.", arg)
			os.exit(1)
		} else if len(opts.song_id) == 0 {
			opts.song_id = arg
		} else {
			fmt.eprintfln("Error: unexpected extra argument '%s'. Try --help.", arg)
			os.exit(1)
		}
	}
	return opts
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

/* ---- Terminal & UI ---- */
foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

term_cols :: proc() -> int {
	ws: struct { row, col, xpixel, ypixel: c.ushort }
	if ioctl(posix.STDOUT_FILENO, 0x5413, &ws) == 0 do return int(ws.col)
	return 0
}

poll_byte :: proc(pfd: ^posix.pollfd, timeout_ms: c.int) -> (u8, bool) {
	ch: u8
	if posix.poll(pfd, 1, timeout_ms) > 0 && .IN in pfd.revents && posix.read(posix.STDIN_FILENO, &ch, 1) == 1 {
		return ch, true
	}
	return 0, false
}

render_status :: proc(track: ^Track, track_num, pos: int, playing: bool, volume: f64, single_mode: bool, first_render: ^bool) {
	defer free_all(context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)

	state   := "[PLAY]" if playing else "[PAUS]"
	cur_sec := pos / SAMPLE_RATE
	tot_sec := track.total_samples / SAMPLE_RATE
	vol_pct := int(math.round(volume * 100.0))
	key     := fmt.tprintf("%s%d", NOTE_NAMES[track.root % 12], int(track.root) / 12 - 1)

	BAR_WIDTH :: 20
	filled := clamp((pos * BAR_WIDTH) / max(track.total_samples, 1), 0, BAR_WIDTH)
	bar: [BAR_WIDTH]u8
	for i in 0..<BAR_WIDTH do bar[i] = '#' if i < filled else '-'

	rows: [COVER_SIZE / 2]string
	rows[0] = fmt.tprintf("%s #%-2d  %s", state, track_num, string(track.serial[:]))
	rows[1] = fmt.tprintf("%-3s %-10s  %3d bpm  vol %3d%%", key, track.scale, track.bpm, vol_pct)
	rows[2] = fmt.tprintf("[%s] %02d:%02d/%02d:%02d", string(bar[:]), cur_sec / 60, cur_sec % 60, tot_sec / 60, tot_sec % 60)
	rows[5] = "[space] play/pause  [<-/->] seek  [r] restart" if single_mode else "[n] next  [p] previous  [space] play/pause  [<-/->] seek"
	rows[6] = "[+/-] volume  [s] save  [b] bookmark  [q] quit" if single_mode else "[r] restart  [+/-] volume  [s] save  [b] bookmark  [q] quit"

	cols := term_cols()
	right_max := max(0, cols - 1 - (COVER_SIZE + 2)) if cols > 0 else 0

	if !first_render^ do strings.write_string(&sb, "\x1b[7A")
	for row in 0..<(COVER_SIZE / 2) {
		strings.write_string(&sb, "\r\x1b[K")
		for x in 0..<COVER_SIZE {
			t := track.cover[row * 2][x]
			b := track.cover[row * 2 + 1][x]
			fmt.sbprintf(&sb, "\x1b[38;2;%d;%d;%d;48;2;%d;%d;%dm▀", t[0], t[1], t[2], b[0], b[1], b[2])
		}
		strings.write_string(&sb, "\x1b[0m")

		if len(rows[row]) > 0 && (cols == 0 || right_max > 0) {
			text := rows[row]
			if cols > 0 && len(text) > right_max do text = text[:right_max]
			fmt.sbprintf(&sb, "  %s", text)
		}
		if row < COVER_SIZE / 2 - 1 do strings.write_byte(&sb, '\n')
	}
	fmt.print(strings.to_string(sb))
	first_render^ = false
}

log_above_ui :: proc(first_render: ^bool, format: string, args: ..any) {
	if !first_render^ do fmt.print("\x1b[7A\r\x1b[K")
	fmt.printf(format, ..args)
	fmt.print("\n")
	first_render^ = true
}

/* ---- Main ---- */
main :: proc() {
	opts := parse_args(os.args)
	if opts.show_help {
		print_help()
		return
	}

	single_mode := len(opts.song_id) > 0
	history: [dynamic]Track
	defer delete(history)

	first_track: Track
	first_samples: []i16
	if single_mode {
		serial, seed, ok := parse_serial(opts.song_id)
		if !ok {
			fmt.eprintfln("Error: invalid song id '%s'. Expected 16 characters from %s.", opts.song_id, ALPHA)
			os.exit(1)
		}
		first_track, first_samples = build_track(serial, seed, 0)
	} else {
		first_track, first_samples = generate_track(u64(u32(time.time_to_unix(time.now()))))
	}
	append(&history, first_track)
	track_idx := 0

	player := Player{samples = first_samples, volume = 1.0, playing = true}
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

	is_tty := posix.isatty(posix.STDIN_FILENO)
	orig_termios: posix.termios
	if is_tty && posix.tcgetattr(posix.STDIN_FILENO, &orig_termios) == .OK {
		raw := orig_termios
		raw.c_lflag -= {.ICANON, .ECHO, .ISIG}
		raw.c_cc[.VMIN], raw.c_cc[.VTIME] = 0, 0
		posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &raw)
	}
	defer if is_tty {
		posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &orig_termios)
	}

	advance :: proc(player: ^Player, history: ^[dynamic]Track, idx: ^int) {
		if idx^ + 1 < len(history) {
			idx^ += 1
			t := history[idx^]
			_, samples := build_track(t.serial, t.seed, t.input_seed)
			swap_track(player, samples)
		} else {
			track, samples := generate_track(splitmix64(history[len(history) - 1].input_seed + 0x9E3779B97F4A7C15))
			append(history, track)
			idx^ = len(history) - 1
			swap_track(player, samples)
		}
	}

	first_render := true
	pfd := posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}

	for running := true; running; {
		sync.mutex_lock(&player.mutex)
		pos, vol, playing, ended := player.pos, player.volume, player.playing, player.ended
		sync.mutex_unlock(&player.mutex)

		if ended {
			if single_mode {
				sync.mutex_lock(&player.mutex)
				player.playing, playing = false, false
				sync.mutex_unlock(&player.mutex)
			} else {
				advance(&player, &history, &track_idx)
				sync.mutex_lock(&player.mutex)
				pos, vol, playing = player.pos, player.volume, player.playing
				sync.mutex_unlock(&player.mutex)
			}
		}

		render_status(&history[track_idx], track_idx + 1, pos, playing, vol, single_mode, &first_render)

		ch, got := poll_byte(&pfd, 50)
		if !got do continue

		switch ch {
		case 'n', 'N':
			if !single_mode do advance(&player, &history, &track_idx)

		case 'p', 'P':
			if single_mode do continue
			if track_idx > 0 {
				track_idx -= 1
				t := history[track_idx]
				_, samples := build_track(t.serial, t.seed, t.input_seed)
				swap_track(&player, samples)
			} else {
				sync.mutex_lock(&player.mutex)
				player.pos, player.ended, player.playing = 0, false, true
				sync.mutex_unlock(&player.mutex)
			}

		case ' ':
			sync.mutex_lock(&player.mutex)
			if player.ended && !player.playing {
				player.pos, player.ended = 0, false
			}
			player.playing = !player.playing
			sync.mutex_unlock(&player.mutex)

		case 'r', 'R':
			sync.mutex_lock(&player.mutex)
			player.pos, player.ended = 0, false
			sync.mutex_unlock(&player.mutex)

		case 's', 'S':
			t := &history[track_idx]
			_, samples := build_track(t.serial, t.seed, t.input_seed)
			filename, err_msg := save_track_wav(t, samples, opts.save_path)
			delete(samples)
			if err_msg == "" {
				log_above_ui(&first_render, "saved %s", filename)
			} else {
				log_above_ui(&first_render, "save error: %s", err_msg)
			}

		case 'b', 'B':
			serial := string(history[track_idx].serial[:])
			added, berr := bookmark_track(serial, opts.bookmark_file)
			switch {
			case berr != nil: log_above_ui(&first_render, "bookmark error: %s", os.error_string(berr))
			case added:       log_above_ui(&first_render, "bookmarked %s -> %s", serial, opts.bookmark_file)
			case:             log_above_ui(&first_render, "already bookmarked %s", serial)
			}

		case '+', '=':
			sync.mutex_lock(&player.mutex)
			player.volume = clamp(player.volume + VOL_STEP, 0.0, 1.0)
			sync.mutex_unlock(&player.mutex)

		case '-', '_':
			sync.mutex_lock(&player.mutex)
			player.volume = clamp(player.volume - VOL_STEP, 0.0, 1.0)
			sync.mutex_unlock(&player.mutex)

		case 0x1b: // Arrow keys: \x1b[C (right) / \x1b[D (left), or SS3 \x1bO...
			b0, ok0 := poll_byte(&pfd, 10)
			if !ok0 || (b0 != '[' && b0 != 'O') do continue
			b1, ok1 := poll_byte(&pfd, 10)
			if !ok1 do continue
			switch b1 {
			case 'C':
				sync.mutex_lock(&player.mutex)
				player.pos = min(player.pos + SEEK_SAMPLES, len(player.samples))
				if player.pos >= len(player.samples) do player.ended = true
				sync.mutex_unlock(&player.mutex)
			case 'D':
				sync.mutex_lock(&player.mutex)
				player.pos, player.ended = max(player.pos - SEEK_SAMPLES, 0), false
				sync.mutex_unlock(&player.mutex)
			}

		case 'q', 'Q', 3:
			running = false
		}
	}

	fmt.println()
}
