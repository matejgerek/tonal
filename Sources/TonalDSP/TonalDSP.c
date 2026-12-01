#include "TonalDSP.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    TonalBiquad filters[TONAL_FILTER_SLOTS];
    float preampDB;
} TonalParams;

struct TonalEngine {
    // ---- shared, written by the main thread -------------------------------
    _Atomic uint32_t seq;          // seqlock: odd while writing
    TonalParams shared;

    _Atomic float mixTarget;
    _Atomic float mixSeconds;
    _Atomic float forcedMix;       // >= 0 means "jump to this value"
    _Atomic double sampleRate;
    _Atomic int resetRequested;
    _Atomic int inputOffset;

    // ---- owned by the audio thread ----------------------------------------
    uint32_t liveSeq;
    TonalParams live;
    int activeCount;               // index of last non-identity filter + 1
    double z1[TONAL_FILTER_SLOTS][TONAL_MAX_CHANNELS];
    double z2[TONAL_FILTER_SLOTS][TONAL_MAX_CHANNELS];
    float gain;                    // smoothed preamp (linear)
    float mix;                     // smoothed dry/wet
    float limiterGain;

    // ---- outputs read by the main thread ----------------------------------
    float scope[TONAL_SCOPE_SIZE];
    _Atomic uint32_t scopeWrite;
    _Atomic uint64_t cycles;
    _Atomic float inputPeak;
    _Atomic float limiterMin;
};

static const float kLimiterCeiling = 0.977f; // ~ -0.2 dBFS

static int is_identity(const TonalBiquad *f) {
    return f->b0 == 1.0 && f->b1 == 0.0 && f->b2 == 0.0 && f->a1 == 0.0 && f->a2 == 0.0;
}

TonalEngine *tonal_engine_create(void) {
    TonalEngine *e = calloc(1, sizeof(TonalEngine));
    if (!e) abort();
    for (int i = 0; i < TONAL_FILTER_SLOTS; i++) {
        e->shared.filters[i].b0 = 1.0;
        e->live.filters[i].b0 = 1.0;
    }
    atomic_store(&e->seq, 2);
    e->liveSeq = 0; // forces the first copy
    atomic_store(&e->mixTarget, 1.0f);
    atomic_store(&e->mixSeconds, 0.2f);
    atomic_store(&e->forcedMix, -1.0f);
    atomic_store(&e->sampleRate, 48000.0);
    atomic_store(&e->limiterMin, 1.0f);
    e->gain = 1.0f;
    e->limiterGain = 1.0f;
    return e;
}

void tonal_engine_destroy(TonalEngine *e) { free(e); }

void tonal_engine_set_filters(TonalEngine *e, const TonalBiquad *filters, float preampDB) {
    if (!filters) return;
    uint32_t s = atomic_load_explicit(&e->seq, memory_order_relaxed);
    atomic_store_explicit(&e->seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    memcpy(e->shared.filters, filters, sizeof(TonalBiquad) * TONAL_FILTER_SLOTS);
    e->shared.preampDB = preampDB;
    atomic_store_explicit(&e->seq, s + 2, memory_order_release);
}

void tonal_engine_set_mix(TonalEngine *e, float target, float seconds) {
    atomic_store(&e->mixSeconds, seconds > 0.001f ? seconds : 0.001f);
    atomic_store(&e->mixTarget, target);
}

void tonal_engine_force_mix(TonalEngine *e, float value) {
    atomic_store(&e->mixTarget, value);
    atomic_store(&e->forcedMix, value);
}

float tonal_engine_current_mix(const TonalEngine *e) { return e->mix; }

void tonal_engine_set_sample_rate(TonalEngine *e, double sr) {
    if (sr > 1000.0) atomic_store(&e->sampleRate, sr);
}

void tonal_engine_set_input_offset(TonalEngine *e, int firstBuffer) {
    atomic_store(&e->inputOffset, firstBuffer > 0 ? firstBuffer : 0);
}

void tonal_engine_request_reset(TonalEngine *e) { atomic_store(&e->resetRequested, 1); }

void tonal_engine_copy_scope(const TonalEngine *e, float *dst, int count) {
    if (!dst || count <= 0) return;
    if (count > TONAL_SCOPE_SIZE) count = TONAL_SCOPE_SIZE;
    uint32_t w = atomic_load_explicit(&((TonalEngine *)e)->scopeWrite, memory_order_acquire);
    uint32_t start = w - (uint32_t)count;
    for (int i = 0; i < count; i++) {
        dst[i] = e->scope[(start + (uint32_t)i) & (TONAL_SCOPE_SIZE - 1)];
    }
}

uint64_t tonal_engine_cycles(const TonalEngine *e) {
    return atomic_load_explicit(&((TonalEngine *)e)->cycles, memory_order_relaxed);
}

float tonal_engine_take_input_peak(TonalEngine *e) {
    return atomic_exchange(&e->inputPeak, 0.0f);
}

float tonal_engine_take_limiter_min_gain(TonalEngine *e) {
    return atomic_exchange(&e->limiterMin, 1.0f);
}

static void pull_params(TonalEngine *e) {
    uint32_t s1 = atomic_load_explicit(&e->seq, memory_order_acquire);
    if (s1 == e->liveSeq || (s1 & 1u)) return;
    TonalParams copy;
    memcpy(&copy, &e->shared, sizeof(copy));
    atomic_thread_fence(memory_order_acquire);
    uint32_t s2 = atomic_load_explicit(&e->seq, memory_order_relaxed);
    if (s1 != s2) return; // writer raced us; try again next buffer
    e->live = copy;
    e->liveSeq = s1;
    int last = 0;
    for (int i = 0; i < TONAL_FILTER_SLOTS; i++) {
        if (!is_identity(&e->live.filters[i])) last = i + 1;
    }
    // Filters that became identity keep their (decaying) state harmlessly; but
    // if we shrink activeCount we must zero the states we stop running so they
    // do not resurrect stale energy later.
    for (int i = last; i < e->activeCount; i++) {
        memset(e->z1[i], 0, sizeof(e->z1[i]));
        memset(e->z2[i], 0, sizeof(e->z2[i]));
    }
    e->activeCount = last;
}

void tonal_engine_process(TonalEngine *e, const AudioBufferList *in, AudioBufferList *out) {
    if (!out) return;

    if (atomic_exchange(&e->resetRequested, 0)) {
        memset(e->z1, 0, sizeof(e->z1));
        memset(e->z2, 0, sizeof(e->z2));
        e->limiterGain = 1.0f;
        e->gain = powf(10.0f, e->live.preampDB / 20.0f);
    }
    pull_params(e);

    float forced = atomic_exchange(&e->forcedMix, -1.0f);
    if (forced >= 0.0f) e->mix = forced;

    // --- gather channel pointers -------------------------------------------
    const float *inPtr[TONAL_MAX_CHANNELS];
    int inStride[TONAL_MAX_CHANNELS];
    int nIn = 0;
    uint32_t inFrames = UINT32_MAX;
    if (in) {
        UInt32 first = (UInt32)atomic_load_explicit(&e->inputOffset, memory_order_relaxed);
        if (first >= in->mNumberBuffers) first = 0;
        for (UInt32 b = first; b < in->mNumberBuffers && nIn < TONAL_MAX_CHANNELS; b++) {
            const AudioBuffer *buf = &in->mBuffers[b];
            UInt32 ch = buf->mNumberChannels ? buf->mNumberChannels : 1;
            if (!buf->mData) continue;
            uint32_t frames = buf->mDataByteSize / (uint32_t)(sizeof(float) * ch);
            if (frames < inFrames) inFrames = frames;
            for (UInt32 c = 0; c < ch && nIn < TONAL_MAX_CHANNELS; c++) {
                inPtr[nIn] = (const float *)buf->mData + c;
                inStride[nIn] = (int)ch;
                nIn++;
            }
        }
    }
    if (nIn == 0) inFrames = 0;

    float *outPtr[TONAL_MAX_CHANNELS];
    int outStride[TONAL_MAX_CHANNELS];
    int nOut = 0;
    uint32_t outFrames = UINT32_MAX;
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer *buf = &out->mBuffers[b];
        UInt32 ch = buf->mNumberChannels ? buf->mNumberChannels : 1;
        if (!buf->mData) continue;
        uint32_t frames = buf->mDataByteSize / (uint32_t)(sizeof(float) * ch);
        if (frames < outFrames) outFrames = frames;
        if (nOut + (int)ch > TONAL_MAX_CHANNELS) {
            // Too many channels for us to process; silence the extras.
            memset(buf->mData, 0, buf->mDataByteSize);
            continue;
        }
        for (UInt32 c = 0; c < ch; c++) {
            outPtr[nOut] = (float *)buf->mData + c;
            outStride[nOut] = (int)ch;
            nOut++;
        }
    }
    if (nOut == 0 || outFrames == UINT32_MAX) return;

    const double sr = atomic_load_explicit(&e->sampleRate, memory_order_relaxed);
    const float targetGain = powf(10.0f, e->live.preampDB / 20.0f);
    const float gainCoef = 1.0f - expf(-1.0f / (0.015f * (float)sr));   // 15 ms
    const float releaseCoef = 1.0f - expf(-1.0f / (0.120f * (float)sr)); // 120 ms
    const float mixTarget = atomic_load_explicit(&e->mixTarget, memory_order_relaxed);
    const float mixStep = 1.0f / (atomic_load_explicit(&e->mixSeconds, memory_order_relaxed) * (float)sr);
    const int count = e->activeCount;

    uint32_t scopeW = atomic_load_explicit(&e->scopeWrite, memory_order_relaxed);
    float peakIn = 0.0f;
    float limMin = 1.0f;
    float tmp[TONAL_MAX_CHANNELS];

    for (uint32_t f = 0; f < outFrames; f++) {
        // Parameter smoothing.
        e->gain += (targetGain - e->gain) * gainCoef;
        if (e->mix < mixTarget) { e->mix += mixStep; if (e->mix > mixTarget) e->mix = mixTarget; }
        else if (e->mix > mixTarget) { e->mix -= mixStep; if (e->mix < mixTarget) e->mix = mixTarget; }
        const float mix = e->mix;
        const float g = e->gain;

        float framePeak = 0.0f;
        for (int k = 0; k < nOut; k++) {
            float x = 0.0f;
            if (f < inFrames) {
                int src = k < nIn ? k : nIn - 1;
                x = inPtr[src][(size_t)f * (size_t)inStride[src]];
            }
            float ax = fabsf(x);
            if (ax > peakIn) peakIn = ax;

            double y = x;
            for (int i = 0; i < count; i++) {
                const TonalBiquad *q = &e->live.filters[i];
                double o = q->b0 * y + e->z1[i][k];
                e->z1[i][k] = q->b1 * y - q->a1 * o + e->z2[i][k];
                e->z2[i][k] = q->b2 * y - q->a2 * o;
                y = o;
            }
            float wet = (float)y * g;
            float v = x + (wet - x) * mix;
            if (!isfinite(v)) v = 0.0f;
            tmp[k] = v;
            float av = fabsf(v);
            if (av > framePeak) framePeak = av;
        }

        // Safety limiter: instant attack, smooth release. Only engages if the
        // (already headroom-compensated) signal would clip.
        if (framePeak * e->limiterGain > kLimiterCeiling) {
            e->limiterGain = kLimiterCeiling / framePeak;
        } else {
            e->limiterGain += (1.0f - e->limiterGain) * releaseCoef;
        }
        if (e->limiterGain < limMin) limMin = e->limiterGain;

        float mono = 0.0f;
        for (int k = 0; k < nOut; k++) {
            float v = tmp[k] * e->limiterGain;
            outPtr[k][(size_t)f * (size_t)outStride[k]] = v;
            if (k < 2) mono += v;
        }
        e->scope[scopeW & (TONAL_SCOPE_SIZE - 1)] = nOut > 1 ? mono * 0.5f : mono;
        scopeW++;
    }

    // Flush denormal-ish filter state when the signal is silent.
    if (peakIn == 0.0f) {
        for (int i = 0; i < count; i++)
            for (int k = 0; k < nOut; k++) {
                if (fabs(e->z1[i][k]) < 1e-15) e->z1[i][k] = 0.0;
                if (fabs(e->z2[i][k]) < 1e-15) e->z2[i][k] = 0.0;
            }
    }

    atomic_store_explicit(&e->scopeWrite, scopeW, memory_order_release);
    atomic_fetch_add_explicit(&e->cycles, 1, memory_order_relaxed);

    float prevPeak = atomic_load_explicit(&e->inputPeak, memory_order_relaxed);
    if (peakIn > prevPeak) atomic_store_explicit(&e->inputPeak, peakIn, memory_order_relaxed);
    float prevLim = atomic_load_explicit(&e->limiterMin, memory_order_relaxed);
    if (limMin < prevLim) atomic_store_explicit(&e->limiterMin, limMin, memory_order_relaxed);
}

OSStatus tonal_engine_ioproc(AudioObjectID device,
                             const AudioTimeStamp *now,
                             const AudioBufferList *inputData,
                             const AudioTimeStamp *inputTime,
                             AudioBufferList *outputData,
                             const AudioTimeStamp *outputTime,
                             void *clientData) {
    (void)device; (void)now; (void)inputTime; (void)outputTime;
    if (clientData) tonal_engine_process((TonalEngine *)clientData, inputData, outputData);
    return noErr;
}
