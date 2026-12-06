#include "std/base/base_include.h"
#include "std/os/os_include.h"
#include "std/audio/audio.h"

#include "std/base/base_include.c"
#include "std/os/os_include.c"
#include "std/audio/audio.c"


/* ---- WAV output ---- */
static void w16_le(uint8_t *buf, uint16_t v) { buf[0] = v & 255; buf[1] = (v >> 8) & 255; }
static void w32_le(uint8_t *buf, uint32_t v) { w16_le(buf, v & 65535); w16_le(buf + 2, v >> 16); }

global const uint32_t SAMPLE_RATE = 44100;
global const uint8_t ALPHA[] = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
global const uint8_t HARMONY_TABLE[4][4] = {
    {0, 5, 2, 6},   // Prog 0: I  - vi - iii - V  (pop/rock)
    {0, 6, 5, 6},   // Prog 1: I  - V  - vi - V   (classical cadence)
    {0, 3, 5, 4},   // Prog 2: I  - IV - vi - V   (doo-wop / 50s)
    {0, 5, 3, 4}    // Prog 3: I  - vi - IV - V   (pop punk / 50s variant)
};

typedef enum Kg_Scale_Type
{
    Kg_Scale_Minor      = 0,  // Aeolian      — Natural minor, sad/serious
    Kg_Scale_Major      = 1,  // Ionian       — Major, happy/bright
    Kg_Scale_Dorian     = 2,  // Dorian       — Minor with raised 6th, cool/jazzy
    Kg_Scale_Phrygian   = 3,  // Phrygian     — Minor with ♭2, dark/Spanish
    Kg_Scale_Lydian     = 4,  // Lydian       — Major with #4, dreamy/floating
    Kg_Scale_Mixolydian = 5,  // Mixolydian   — Major with ♭7, bluesy/rock
    Kg_Scale_Locrian    = 6,  // Locrian      — ♭2 + ♭5, unstable/weird
    Kg_Scale_COUNT      = 7,
} Kg_Scale_Type;

global const uint8_t KG_SCALES[Kg_Scale_COUNT][7] =
{
    [Kg_Scale_Minor]      = { 0, 2, 3, 5, 7, 8, 10 },
    [Kg_Scale_Major]      = { 0, 2, 4, 5, 7, 9, 11 },
    [Kg_Scale_Dorian]     = { 0, 2, 3, 5, 7, 9, 10 },
    [Kg_Scale_Phrygian]   = { 0, 1, 3, 5, 7, 8, 10 },
    [Kg_Scale_Lydian]     = { 0, 2, 4, 6, 7, 9, 11 },
    [Kg_Scale_Mixolydian] = { 0, 2, 4, 5, 7, 9, 10 },
    [Kg_Scale_Locrian]    = { 0, 1, 3, 5, 6, 8, 10 },
};

typedef struct Kg_Rng_State
{
    uint64_t s;
} Kg_Rng_State;

typedef struct Kg_Voice
{
    double ph, f, age, dec, amp;
    uint8_t type;
} Kg_Voice;

internal uint64_t kg_seed_from_serial(Str8 s)
{
    uint64_t h = 0xcbf29ce484222325ULL;
    uint32_t n = 0;
    bool valid = true;
    for (size_t i = 0; i < s.length && valid; i++) {
        uint8_t c = s.cstr[i];
        if (c == '-') continue;
        
        uint8_t upper = upper_from_char(c);
        // ak: find position in ALPHA
        uint32_t pos = 0;
        for (; pos < 32; pos++) {
            if (ALPHA[pos] == upper) break;
        }
        
        if (pos < 32)
        {
            h = (h ^ (uint64_t)pos) * 0x100000001b3ULL;
            n++;
        }
        else
        {
            valid = false;
        }
    }
    return (valid && n == 16) ? hash_split_mix_64(h) : 0;
}

internal Str8 kg_generate_serial(Arena *arena, uint64_t seed)
{
    uint32_t k = 0;
    char *cstr = arena_push(arena, char, 24);
    for (uint32_t i = 0; i < 16; i++)
    {
        if (i && i % 4 == 0) cstr[k++] = '-';
        seed = hash_split_mix_64(seed);
        cstr[k++] = ALPHA[seed & 31];
    }
    cstr[k] = 0;
    return str8_from_cstr(cstr);
}

internal Kg_Rng_State kg_fork_rng(uint64_t seed, uint64_t label)
{
    uint64_t t = seed ^ (label * 0xD6E8FEB86659FD93ULL);
    Kg_Rng_State state = { hash_split_mix_64(t) };
    return state;
}

internal uint32_t kg_rng_random_u32(Kg_Rng_State *rng, uint32_t max)
{
    uint32_t result = (uint32_t)(hash_split_mix_64(rng->s) % max);
    rng->s += 0x9E3779B97F4A7C15ULL;
    return result;
}

internal uint16_t kg_semitone_from_scale_degree(uint8_t degree)
{
    uint16_t semitone = 12 * (degree / 7) + KG_SCALES[Kg_Scale_Minor][degree % 7];
    return semitone;
}

internal double kg_hz_from_midi(uint8_t midi)
{
    double freq_hz = 440.0 * pow(2.0, (midi - 69) / 12.0);
    return freq_hz;
}

internal void kg_voice_trigger(Kg_Voice *voice, uint16_t midi, double amp, double dec)
{
    voice->f = kg_hz_from_midi(midi); voice->age = 0; voice->amp = amp; voice->dec = dec;
}

internal double kg_voice_tick(Kg_Voice *voice)
{
    if (voice->amp <= 0) return 0;
    double p = voice->ph; voice->ph += voice->f / SAMPLE_RATE; if (voice->ph >= 1) voice->ph -= 1;
    double w = voice->type == 0 ? (p < 0.5 ? 1 : -1)      // square
             : voice->type == 1 ? (p < 0.25 ? 1 : -1)     // pulse
             : 2 * p - 1;                             // saw
    double e = exp(-voice->dec * voice->age); voice->age += 1.0 / SAMPLE_RATE;
    return w * voice->amp * e;
}

global uint32_t kg_noise_rng_g = 2463534242u;
internal double kg_noise(void)
{
    kg_noise_rng_g ^= kg_noise_rng_g << 13;
    kg_noise_rng_g ^= kg_noise_rng_g >> 17;
    kg_noise_rng_g ^= kg_noise_rng_g << 5;
    return kg_noise_rng_g / 2147483648.0 - 1.0;
}

internal uint64_t base_main(void)
{
    uint64_t seed = 0;
    Arena *arena = arena_alloc();
    kg_noise_rng_g = 2463534242u;
    // if (argc > 1) {
    //     seed = kg_seed_from_serial(argv[1]);
    //     if (!seed) { fprintf(stderr, "bad serial (need 16 chars from %s)\n", ALPHA); return 1; }
    //     snprintf(serial, sizeof serial, "%s", argv[1]);
    // } else {
        
        uint64_t time_now = time_now_unix();
        Str8 serial = kg_generate_serial(arena, time_now);
        seed = kg_seed_from_serial(serial);
    // }

    // ak: one random stream per layer of the music
    Kg_Rng_State rng_key  = kg_fork_rng(seed, 1),
                rng_chord = kg_fork_rng(seed, 2),
                rng_bass  = kg_fork_rng(seed, 3),
                rng_lead  = kg_fork_rng(seed, 4),
                rng_drum  = kg_fork_rng(seed, 5);

    uint16_t root = 45 + kg_rng_random_u32(&rng_key, 12);
    uint16_t bpm  = 120 + 5 * kg_rng_random_u32(&rng_key, 3);        // 120/125/130
    const uint8_t *harmony = HARMONY_TABLE[kg_rng_random_u32(&rng_chord, 4)];
    uint8_t kickstyle = kg_rng_random_u32(&rng_drum, 2);

    uint32_t bars = 32; // TODO(ak): use as arg
    uint32_t rowlen = SAMPLE_RATE * 60 / (bpm * 4);   // 16 rows per bar
    size_t sample_count = (size_t)bars * 16 * rowlen;
    int16_t *out = malloc(sample_count * sizeof *out); // TODO(ak): use arena
    size_t sample_pos = 0;

    Kg_Voice bass = {.type = 0}, arp = {.type = 1}, lead = {.type = 2};
    double kick_age = 99, snare_age = 99, hi_hat_age = 99, kick_phase = 0;
    uint8_t lead_degree = 9;
    const uint8_t pat[4] = {0, 1, 2, 1};

    for (uint32_t bar = 0; bar < bars; bar++)
    {
        uint8_t chord = harmony[bar % 4];
        uint16_t triad[3] = {
            kg_semitone_from_scale_degree(chord),
            kg_semitone_from_scale_degree(chord + 2),
            kg_semitone_from_scale_degree(chord + 4)
        };
        uint8_t arpeggio_playing = (bar % 8) >= 1;
        uint8_t lead_playing     = bar >= 8 && (bar % 8) < 6;

        for (uint32_t r = 0; r < 16; r++)
        {
            if (r % 2 == 0 || kg_rng_random_u32(&rng_bass, 4) == 0)
            {
                uint16_t bass_root      = root + triad[0] - 12;
                bool     bass_octave_up = kg_rng_random_u32(&rng_bass, 5) == 0;
                uint16_t bass_midi      = bass_root + (bass_octave_up ? 12 : 0);
                kg_voice_trigger(&bass, bass_midi, 0.35, 6);
            }
            
            if (arpeggio_playing)
            {
                uint8_t  arp_pattern_idx = r % 4;
                uint8_t  arp_chord_tone  = pat[arp_pattern_idx];
                uint16_t arp_midi        = root + 12 + triad[arp_chord_tone];
                kg_voice_trigger(&arp, arp_midi, 0.14, 12);
            }
            
            if (lead_playing && kg_rng_random_u32(&rng_lead, 10) < 6)
            {
                lead_degree += (uint8_t)kg_rng_random_u32(&rng_lead, 5) - 2;
                if (lead_degree < 7)  lead_degree = 7;
                if (lead_degree > 16) lead_degree = 16;
                
                uint16_t lead_semitone = kg_semitone_from_scale_degree(lead_degree);
                uint16_t lead_midi     = root + 12 + lead_semitone;
                kg_voice_trigger(&lead, lead_midi, 0.2, 5);
            }
            
            if (kickstyle ? (r % 4 == 0) : (r == 0 || r == 6 || r == 8 || r == 10)) kick_age = 0;
            if (r == 4 || r == 12) snare_age = 0;
            if (r % 2 == 1) hi_hat_age = 0;

            for (uint32_t i = 0; i < rowlen; i++)
            {
                double s = kg_voice_tick(&bass) + kg_voice_tick(&arp) + kg_voice_tick(&lead);
                kick_phase += (50 + 150 * exp(-30 * kick_age)) / SAMPLE_RATE;
                s += sin(2 * PI_F32 * kick_phase) * exp(-8 * kick_age) * 0.6;
                s += kg_noise() * exp(-18 * snare_age) * 0.25;
                s += kg_noise() * exp(-60 * hi_hat_age) * 0.10;
                kick_age += 1.0 / SAMPLE_RATE; snare_age += 1.0 / SAMPLE_RATE; hi_hat_age += 1.0 / SAMPLE_RATE;
                out[sample_pos++] = (int16_t)(tanh(s) * 30000);
            }
        }
    }

    Arena_Temp scratch = arena_scratch_begin(NULL, 0);
    Str8 filename = str8f(scratch.arena, "%.*s.wav", (int)serial.length, serial.cstr);
    Fs_File file = fs_file_open(filename, Fs_Access_Flag_Write | Fs_Access_Flag_CreateNew);
    if (fs_file_is_zero(file)) { arena_scratch_end(scratch); return 1; }

    uint32_t bytes = (uint32_t)(sample_count * 2);
    uint64_t offset = 0;
    uint8_t buf[4];

    fs_file_write(file, "RIFF", rng1_u64(offset, offset + 4)); offset += 4;
    w32_le(buf, 36 + bytes);
    fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    fs_file_write(file, "WAVEfmt ", rng1_u64(offset, offset + 8)); offset += 8;

    w32_le(buf, 16);       fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    w16_le(buf, 1);        fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    w16_le(buf, 1);        fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    w32_le(buf, SAMPLE_RATE); fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    w32_le(buf, SAMPLE_RATE * 2); fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    w16_le(buf, 2);        fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    w16_le(buf, 16);       fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;

    fs_file_write(file, "data", rng1_u64(offset, offset + 4)); offset += 4;
    w32_le(buf, bytes);    fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;

    for (size_t i = 0; i < sample_count; i++) {
        w16_le(buf, (uint16_t)out[i]);
        fs_file_write(file, buf, rng1_u64(offset, offset + 2));
        offset += 2;
    }

    fs_file_close(file);
    arena_scratch_end(scratch);

    printf("serial %.*s  key %d  %d bpm  -> %.*s\n", (int)serial.length, serial.cstr, root, bpm, (int)filename.length, filename.cstr);
    free(out);
    return 0;
}
