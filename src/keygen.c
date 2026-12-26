#include "std/base/base_include.h"
#include "std/os/os_include.h"
#include "std/audio/audio.h"

#include "std/base/base_include.c"
#include "std/os/os_include.c"
#include "std/audio/audio.c"

static void w16_le(uint8_t *buf, uint16_t v) { buf[0] = v & 255; buf[1] = (v >> 8) & 255; }
static void w32_le(uint8_t *buf, uint32_t v) { w16_le(buf, v & 65535); w16_le(buf + 2, v >> 16); }

global const uint32_t SAMPLE_RATE = 44100;
global const uint8_t  ALPHA[]     = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

/* ---- Music tables ---- */
global const uint8_t HARMONY_TABLE[8][4] = {
    {0, 5, 2, 4},   // I  - vi  - iii - V
    {0, 4, 5, 3},   // I  - V   - vi  - IV  (pop/anthem)
    {0, 5, 3, 4},   // I  - vi  - IV  - V   (50s)
    {0, 6, 5, 6},   // i  - VII - VI  - VII (classic keygen / chiptune)
    {0, 3, 6, 4},   // i  - iv  - VII - V   (dramatic minor)
    {5, 3, 0, 4},   // vi - IV  - I   - V   (uplifting)
    {0, 2, 5, 3},   // i  - III - VI  - iv  (melodic)
    {0, 1, 6, 0},   // i  - II  - VII - i   (phrygian/dark)
};

global const uint8_t ARP_PATTERNS[5][4] = {
    {0, 1, 2, 1},   // up-down
    {0, 1, 2, 0},   // up
    {2, 1, 0, 1},   // down-up
    {0, 2, 1, 2},   // wide
    {0, 0, 1, 2},   // stutter
};

// 16-bit rhythm masks (bit 0 = row 0, bit 15 = row 15)
global const uint16_t BASS_MASKS[5]  = { 0x5555, 0xFFFF, 0x9249, 0x5455, 0x1111 };
global const uint16_t KICK_MASKS[5]  = { 0x1111, 0x0541, 0x1511, 0x4105, 0x0909 };
global const uint16_t SNARE_MASKS[4] = { 0x1010, 0x1008, 0x9010, 0x1210 };
global const uint16_t HAT_MASKS[4]   = { 0xAAAA, 0xFFFF, 0x5555, 0xEEEE };

// 4-section song arrangements (8 sections of 4 bars = 32 bars)
// Bitmask per section: bit 0 = bass, bit 1 = arp, bit 2 = lead, bit 3 = drums
global const uint8_t ARRANGEMENTS[4][8] = {
    { 0x9, 0xB, 0xF, 0xF, 0x3, 0xB, 0xF, 0xF }, // Classic build -> drop -> breakdown -> climax
    { 0xF, 0xF, 0xB, 0xF, 0x9, 0xF, 0xF, 0xB }, // Full energy intro -> strip back -> finale
    { 0x2, 0xA, 0xB, 0xF, 0xF, 0x7, 0xF, 0xF }, // Arp intro -> drums in -> full -> drumless bridge
    { 0x1, 0x9, 0xF, 0xF, 0xB, 0xF, 0xD, 0xF }, // Bass intro -> drums -> full -> lead solo
};

typedef enum Kg_Scale_Type
{
    Kg_Scale_Minor      = 0,  // Aeolian
    Kg_Scale_Major      = 1,  // Ionian
    Kg_Scale_Dorian     = 2,  // Dorian
    Kg_Scale_Phrygian   = 3,  // Phrygian
    Kg_Scale_Lydian     = 4,  // Lydian
    Kg_Scale_Mixolydian = 5,  // Mixolydian
    Kg_Scale_Locrian    = 6,  // Locrian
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
    double  ph, f, age, dec, amp;
    double  vib_rate, vib_depth;
    uint8_t type; // 0 = square, 1 = 25% pulse, 2 = saw, 3 = triangle
} Kg_Voice;

/* ---- Serial & RNG ---- */
internal uint64_t kg_seed_from_serial(Str8 s)
{
    uint64_t h = 0xcbf29ce484222325ULL;
    uint32_t n = 0;
    bool valid = true;
    for (size_t i = 0; i < s.length && valid; i++)
    {
        uint8_t c = s.cstr[i];
        if (c == '-') continue;

        uint8_t upper = upper_from_char(c);
        uint32_t pos = 0;
        for (; pos < 32; pos++)
        {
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

/* ---- Pitch & Synthesis ---- */
internal uint16_t kg_semitone_from_scale_degree(Kg_Scale_Type scale, uint8_t degree)
{
    return (uint16_t)(12 * (degree / 7) + KG_SCALES[scale][degree % 7]);
}

internal double kg_hz_from_midi(uint16_t midi)
{
    return 440.0 * pow(2.0, ((int)midi - 69) / 12.0);
}

internal void kg_voice_trigger(Kg_Voice *voice, uint16_t midi, double amp, double dec)
{
    voice->f   = kg_hz_from_midi(midi);
    voice->age = 0;
    voice->amp = amp;
    voice->dec = dec;
}

internal double kg_voice_tick(Kg_Voice *voice)
{
    if (voice->amp <= 0) return 0;
    
    double freq = voice->f;
    if (voice->vib_depth > 0.0)
    {
        freq *= 1.0 + voice->vib_depth * sin(2.0 * PI_F32 * voice->vib_rate * voice->age);
    }
    
    double p = voice->ph;
    voice->ph += freq / SAMPLE_RATE;
    if (voice->ph >= 1.0) voice->ph -= 1.0;
    
    double w = 0.0;
    switch (voice->type)
    {
        case 0: w = (p < 0.5)  ? 1.0 : -1.0;                break; // square
        case 1: w = (p < 0.25) ? 1.0 : -1.0;                break; // 25% pulse
        case 2: w = 2.0 * p - 1.0;                          break; // saw
        case 3: w = 4.0 * fabs(p - 0.5) - 1.0;              break; // triangle
    }
    
    double e = exp(-voice->dec * voice->age);
    voice->age += 1.0 / SAMPLE_RATE;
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

/* ---- Motif Generator ---- */
internal void kg_generate_motif(Kg_Rng_State *rng, int8_t out_steps[16], uint8_t density)
{
    int8_t deg = 7 + (int8_t)kg_rng_random_u32(rng, 5);
    for (uint32_t i = 0; i < 16; i++)
    {
        // Bias toward landing on strong beats (0, 4, 8, 12)
        uint32_t chance = (i % 4 == 0) ? (density + 2) : density;
        if (kg_rng_random_u32(rng, 10) < chance)
        {
            deg += (int8_t)kg_rng_random_u32(rng, 5) - 2;
            if (deg < 7)  deg = 7;
            if (deg > 16) deg = 16;
            out_steps[i] = deg;
        }
        else
        {
            out_steps[i] = -1; // rest
        }
    }
}

/* ---- Main ---- */
internal uint64_t base_main(void)
{
    Arena *arena = arena_alloc();
    kg_noise_rng_g = 2463534242u;
    
    uint64_t time_now = time_now_unix();
    Str8     serial   = kg_generate_serial(arena, time_now);
    uint64_t seed     = kg_seed_from_serial(serial);
    
    // One independent RNG stream per musical layer
    Kg_Rng_State rng_key   = kg_fork_rng(seed, 1);
    Kg_Rng_State rng_chord = kg_fork_rng(seed, 2);
    Kg_Rng_State rng_bass  = kg_fork_rng(seed, 3);
    Kg_Rng_State rng_lead  = kg_fork_rng(seed, 4);
    Kg_Rng_State rng_drum  = kg_fork_rng(seed, 5);
    
    // Global song identity
    Kg_Scale_Type scale   = (Kg_Scale_Type)kg_rng_random_u32(&rng_key, Kg_Scale_COUNT);
    uint16_t      root    = (uint16_t)(43 + kg_rng_random_u32(&rng_key, 12));      // G2..F#3
    uint16_t      bpm     = (uint16_t)(100 + 5 * kg_rng_random_u32(&rng_key, 13)); // 100..160 BPM
    const uint8_t *harmony     = HARMONY_TABLE[kg_rng_random_u32(&rng_chord, 8)];
    const uint8_t *arrangement = ARRANGEMENTS[kg_rng_random_u32(&rng_key, 4)];
    
    // Rhythm & arp identity
    uint16_t bass_mask  = BASS_MASKS[kg_rng_random_u32(&rng_bass, 5)];
    uint16_t kick_mask  = KICK_MASKS[kg_rng_random_u32(&rng_drum, 5)];
    uint16_t snare_mask = SNARE_MASKS[kg_rng_random_u32(&rng_drum, 4)];
    uint16_t hat_mask   = HAT_MASKS[kg_rng_random_u32(&rng_drum, 4)];
    const uint8_t *arp_pat = ARP_PATTERNS[kg_rng_random_u32(&rng_chord, 5)];
    uint32_t arp_step_div  = 1 + kg_rng_random_u32(&rng_chord, 2); // 1 = 16ths, 2 = 8ths
    
    // Synth patches
    Kg_Voice bass = { .type = (uint8_t)kg_rng_random_u32(&rng_bass, 4) };
    Kg_Voice arp  = { .type = (uint8_t)kg_rng_random_u32(&rng_chord, 3) };
    Kg_Voice lead = {
        .type      = (uint8_t)kg_rng_random_u32(&rng_lead, 4),
        .vib_rate  = 5.0 + kg_rng_random_u32(&rng_lead, 4),
        .vib_depth = (kg_rng_random_u32(&rng_lead, 2) == 0) ? 0.008 : 0.0,
    };
    
    double bass_dec = 4.0 + kg_rng_random_u32(&rng_bass, 8);
    double arp_dec  = 8.0 + kg_rng_random_u32(&rng_chord, 12);
    double lead_dec = 3.0 + kg_rng_random_u32(&rng_lead, 7);
    
    // Pre-generate A and B lead motifs so the song has a memorable hook
    uint8_t lead_density = (uint8_t)(3 + kg_rng_random_u32(&rng_lead, 4));
    int8_t  motif_a[16];
    int8_t  motif_b[16];
    kg_generate_motif(&rng_lead, motif_a, lead_density);
    kg_generate_motif(&rng_lead, motif_b, lead_density);
    
    uint32_t bars         = 32;
    uint32_t rowlen       = SAMPLE_RATE * 60 / (bpm * 4); // 16 rows per bar
    size_t   sample_count = (size_t)bars * 16 * rowlen;
    int16_t *out          = malloc(sample_count * sizeof *out);
    size_t   sample_pos   = 0;
    
    double kick_age = 99, snare_age = 99, hi_hat_age = 99, kick_phase = 0;
    
    for (uint32_t bar = 0; bar < bars; bar++)
    {
        uint8_t section_mask = arrangement[(bar / 4) % 8];
        bool bass_on  = (section_mask & 1) != 0;
        bool arp_on   = (section_mask & 2) != 0;
        bool lead_on  = (section_mask & 4) != 0;
        bool drums_on = (section_mask & 8) != 0;
        
        uint8_t chord = harmony[bar % 4];
        uint16_t triad[3] = {
            kg_semitone_from_scale_degree(scale, chord),
            kg_semitone_from_scale_degree(scale, chord + 2),
            kg_semitone_from_scale_degree(scale, chord + 4),
        };
        
        // Alternate motifs: A, A, A, B
        const int8_t *active_motif = ((bar % 4) == 3) ? motif_b : motif_a;
        
        for (uint32_t r = 0; r < 16; r++)
        {
            if (bass_on && ((bass_mask >> r) & 1))
            {
                uint16_t bass_root      = root + triad[0] - 12;
                bool     bass_octave_up = (r % 4 == 2) && (kg_rng_random_u32(&rng_bass, 3) == 0);
                kg_voice_trigger(&bass, bass_root + (bass_octave_up ? 12 : 0), 0.35, bass_dec);
            }
            
            if (arp_on && (r % arp_step_div == 0))
            {
                uint8_t  arp_chord_tone = arp_pat[(r / arp_step_div) % 4];
                uint16_t arp_midi       = root + 12 + triad[arp_chord_tone];
                kg_voice_trigger(&arp, arp_midi, 0.14, arp_dec);
            }
            
            if (lead_on && active_motif[r] >= 0)
            {
                // Shift motif slightly with the chord so it stays harmonic
                uint8_t  deg           = (uint8_t)active_motif[r] + (chord % 3);
                uint16_t lead_semitone = kg_semitone_from_scale_degree(scale, deg);
                uint16_t lead_midi     = root + 12 + lead_semitone;
                kg_voice_trigger(&lead, lead_midi, 0.22, lead_dec);
            }
            
            if (drums_on)
            {
                if ((kick_mask  >> r) & 1) { kick_age = 0; kick_phase = 0; }
                if ((snare_mask >> r) & 1) snare_age  = 0;
                if ((hat_mask   >> r) & 1) hi_hat_age = 0;
            }
            
            for (uint32_t i = 0; i < rowlen; i++)
            {
                double s = kg_voice_tick(&bass) + kg_voice_tick(&arp) + kg_voice_tick(&lead);
                kick_phase += (50.0 + 150.0 * exp(-30.0 * kick_age)) / SAMPLE_RATE;
                s += sin(2.0 * PI_F32 * kick_phase) * exp(-8.0 * kick_age) * 0.6;
                s += kg_noise() * exp(-18.0 * snare_age) * 0.25;
                s += kg_noise() * exp(-60.0 * hi_hat_age) * 0.10;
                
                kick_age   += 1.0 / SAMPLE_RATE;
                snare_age  += 1.0 / SAMPLE_RATE;
                hi_hat_age += 1.0 / SAMPLE_RATE;
                
                out[sample_pos++] = (int16_t)(tanh(s) * 30000.0);
            }
        }
    }
    
    /* ---- Write WAV file ---- */
    Arena_Temp scratch = arena_scratch_begin(NULL, 0);
    Str8 filename = str8f(scratch.arena, "%.*s.wav", (int)serial.length, serial.cstr);
    Fs_File file = fs_file_open(filename, Fs_Access_Flag_Write | Fs_Access_Flag_CreateNew);
    if (fs_file_is_zero(file)) { free(out); arena_scratch_end(scratch); return 1; }
    
    uint32_t bytes  = (uint32_t)(sample_count * 2);
    uint64_t offset = 0;
    uint8_t  buf[4];
    
    fs_file_write(file, "RIFF", rng1_u64(offset, offset + 4)); offset += 4;
    w32_le(buf, 36 + bytes);
    fs_file_write(file, buf, rng1_u64(offset, offset + 4));    offset += 4;
    fs_file_write(file, "WAVEfmt ", rng1_u64(offset, offset + 8)); offset += 8;
    
    w32_le(buf, 16);              fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    w16_le(buf, 1);               fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    w16_le(buf, 1);               fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    w32_le(buf, SAMPLE_RATE);     fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    w32_le(buf, SAMPLE_RATE * 2); fs_file_write(file, buf, rng1_u64(offset, offset + 4)); offset += 4;
    w16_le(buf, 2);               fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    w16_le(buf, 16);              fs_file_write(file, buf, rng1_u64(offset, offset + 2)); offset += 2;
    
    fs_file_write(file, "data", rng1_u64(offset, offset + 4)); offset += 4;
    w32_le(buf, bytes);
    fs_file_write(file, buf, rng1_u64(offset, offset + 4));    offset += 4;
    
    // Single bulk write instead of per-sample syscalls (assumes little-endian host)
    fs_file_write(file, out, rng1_u64(offset, offset + bytes));
    
    fs_file_close(file);
    arena_scratch_end(scratch);
    
    printf("serial %.*s  key %d  scale %d  %d bpm  -> %.*s\n",
           (int)serial.length, serial.cstr, root, scale, bpm, (int)filename.length, filename.cstr);
    
    free(out);
    return 0;
}
