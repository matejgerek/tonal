#ifndef TONAL_DSP_H
#define TONAL_DSP_H

#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

/// Fixed number of filter slots. The Swift side always sends exactly this many
/// (identity filters for unused slots) so filter state stays continuous when
/// the user toggles features on and off.
#define TONAL_FILTER_SLOTS 24
#define TONAL_MAX_CHANNELS 8
#define TONAL_SCOPE_SIZE 8192

/// Normalised biquad (a0 == 1), Transposed Direct Form II.
typedef struct {
    double b0, b1, b2, a1, a2;
} TonalBiquad;

typedef struct TonalEngine TonalEngine;

TonalEngine *tonal_engine_create(void);
void tonal_engine_destroy(TonalEngine *engine);

/// Main thread: publish a new filter set. `filters` must hold TONAL_FILTER_SLOTS entries.
/// Lock-free (seqlock); the audio thread picks it up at the next buffer.
void tonal_engine_set_filters(TonalEngine *engine, const TonalBiquad *_Nullable filters, float preampDB);

/// Main thread: crossfade between dry (0) and processed (1) over `seconds`.
void tonal_engine_set_mix(TonalEngine *engine, float target, float seconds);
/// Immediately jump the mix (used before starting so playback fades in).
void tonal_engine_force_mix(TonalEngine *engine, float value);
float tonal_engine_current_mix(const TonalEngine *engine);

void tonal_engine_set_sample_rate(TonalEngine *engine, double sampleRate);
/// Index of the first input buffer that belongs to the tap (earlier buffers are
/// a sub-device's own inputs, e.g. a headset mic, and are ignored).
void tonal_engine_set_input_offset(TonalEngine *engine, int firstBuffer);
/// Clears filter state on the next buffer (call when (re)starting).
void tonal_engine_request_reset(TonalEngine *engine);

/// Copies the most recent `count` post-EQ mono samples (count <= TONAL_SCOPE_SIZE).
void tonal_engine_copy_scope(const TonalEngine *engine, float *_Nullable destination, int count);
/// Number of IO cycles processed so far (health check).
uint64_t tonal_engine_cycles(const TonalEngine *engine);
/// Peak absolute input level seen since the last call (resets it).
float tonal_engine_take_input_peak(TonalEngine *engine);
/// How hard the safety limiter worked since the last call, as minimum gain (1 = untouched).
float tonal_engine_take_limiter_min_gain(TonalEngine *engine);

/// Process one block. Input = tap stream(s), output = device stream(s). Float32 only.
void tonal_engine_process(TonalEngine *engine, const AudioBufferList *_Nullable input, AudioBufferList *_Nullable output);

/// CoreAudio IOProc. Pass the TonalEngine pointer as client data.
OSStatus tonal_engine_ioproc(AudioObjectID device,
                             const AudioTimeStamp * now,
                             const AudioBufferList * inputData,
                             const AudioTimeStamp * inputTime,
                             AudioBufferList * outputData,
                             const AudioTimeStamp * outputTime,
                             void *_Nullable clientData);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
