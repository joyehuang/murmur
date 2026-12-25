#include "murmur_speexdsp_config.h"
#include "murmur_aec.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "fftwrap.h"
#include "speex_echo.h"
#include "speex_preprocess.h"
#include "speex_resampler.h"

/* Defined in mdf.c (Murmur addition). */
void murmur_speex_echo_scale_filter(SpeexEchoState *st, float factor);

/* Reference frames the magnitude model looks back over (tolerates acoustic delay error). */
#define MURMUR_LOOKBACK 6
/* Frames the processed output stays active after the reference goes quiet (room tail). */
#define MURMUR_HOLD_FRAMES 30
#define MURMUR_ERL_INIT 300.0f
#define MURMUR_ERL_MAX 1000.0f
#define MURMUR_OVERSUBTRACT 2.0f
#define MURMUR_GAIN_FLOOR 0.06f
/* Volume-scaled reference power (~ -80 dBFS) below which playback counts as silent. */
#define MURMUR_REF_ACTIVE_POWER 1e-8f
#define MURMUR_MUTED_GAIN 1e-4f

struct MurmurEchoCanceller {
    int N, K, taps, rate;
    SpeexEchoState *echo;
    SpeexPreprocessState *pre;
    void *fft;
    float *win, *eprev, *xprev, *ola, *xdelay, *rawdelay, *xhist, *es, *xs, *erl, *gain, *fe, *fx, *spec_e, *spec_x, *tmp, *xmax, *epow;
    spx_int16_t *mi, *ri, *eo;
    int xh_pos, hold;
    float weight;
    float playback_gain; /* current playback gain (0 = muted) */
    float filter_gain;  /* gain the linear filter was learned at */
};

static float *vi_alloc(int n) { return (float *)calloc((size_t)n, sizeof(float)); }

static spx_int16_t vi_to_s16(float v) {
    float s = v * 32767.0f;
    if (s > 32767.0f) s = 32767.0f;
    if (s < -32768.0f) s = -32768.0f;
    return (spx_int16_t)lrintf(s);
}

MurmurEchoCanceller *vi_aec_create(int frame_size, int filter_length, int sample_rate) {
    MurmurEchoCanceller *st = (MurmurEchoCanceller *)calloc(1, sizeof(MurmurEchoCanceller));
    if (!st) return NULL;
    int N = frame_size;
    st->N = N; st->K = N + 1; st->taps = filter_length; st->rate = sample_rate;
    st->echo = speex_echo_state_init(N, filter_length);
    speex_echo_ctl(st->echo, SPEEX_ECHO_SET_SAMPLING_RATE, &sample_rate);
    st->pre = speex_preprocess_state_init(N, sample_rate);
    int on = 1, off = 0, noise = -3, sup = -40, sup_active = -15;
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_ECHO_STATE, st->echo);
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_DENOISE, &on);
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noise);
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_AGC, &off);
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_DEREVERB, &off);
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, &sup);
    speex_preprocess_ctl(st->pre, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, &sup_active);
    st->fft = spx_fft_init(2 * N);
    st->win = vi_alloc(2 * N);
    for (int i = 0; i < 2 * N; i++) st->win[i] = sqrtf(0.5f - 0.5f * cosf(2.0f * (float)M_PI * (float)i / (float)(2 * N)));
    st->eprev = vi_alloc(N); st->xprev = vi_alloc(N); st->ola = vi_alloc(N); st->xdelay = vi_alloc(N);
    st->rawdelay = vi_alloc(2 * N);
    st->xhist = vi_alloc(MURMUR_LOOKBACK * st->K);
    st->es = vi_alloc(st->K); st->xs = vi_alloc(st->K); st->erl = vi_alloc(st->K); st->gain = vi_alloc(st->K);
    st->fe = vi_alloc(2 * N); st->fx = vi_alloc(2 * N); st->spec_e = vi_alloc(2 * N); st->spec_x = vi_alloc(2 * N); st->tmp = vi_alloc(2 * N);
    st->xmax = vi_alloc(st->K); st->epow = vi_alloc(st->K);
    st->mi = (spx_int16_t *)calloc((size_t)N, sizeof(spx_int16_t));
    st->ri = (spx_int16_t *)calloc((size_t)N, sizeof(spx_int16_t));
    st->eo = (spx_int16_t *)calloc((size_t)N, sizeof(spx_int16_t));
    for (int k = 0; k < st->K; k++) st->erl[k] = MURMUR_ERL_INIT;
    st->playback_gain = 1.0f;
    st->filter_gain = 0.0f;
    vi_aec_begin(st);
    return st;
}

void vi_aec_destroy(MurmurEchoCanceller *st) {
    if (!st) return;
    speex_preprocess_state_destroy(st->pre);
    speex_echo_state_destroy(st->echo);
    spx_fft_destroy(st->fft);
    free(st->win); free(st->eprev); free(st->xprev); free(st->ola); free(st->xdelay); free(st->rawdelay);
    free(st->xhist); free(st->es); free(st->xs); free(st->erl); free(st->gain);
    free(st->fe); free(st->fx); free(st->spec_e); free(st->spec_x); free(st->tmp); free(st->xmax); free(st->epow);
    free(st->mi); free(st->ri); free(st->eo);
    free(st);
}

void vi_aec_begin(MurmurEchoCanceller *st) {
    int N = st->N;
    /* Push silence through the linear filter so the previous recording's reference history cannot
     * produce a stale echo estimate; silence does not move the learned weights. */
    memset(st->mi, 0, sizeof(spx_int16_t) * (size_t)N);
    memset(st->ri, 0, sizeof(spx_int16_t) * (size_t)N);
    for (int i = 0; i < st->taps / N + 2; i++) speex_echo_cancellation(st->echo, st->mi, st->ri, st->eo);
    memset(st->eprev, 0, sizeof(float) * (size_t)N);
    memset(st->xprev, 0, sizeof(float) * (size_t)N);
    memset(st->ola, 0, sizeof(float) * (size_t)N);
    memset(st->xdelay, 0, sizeof(float) * (size_t)N);
    memset(st->rawdelay, 0, sizeof(float) * (size_t)(2 * N));
    memset(st->xhist, 0, sizeof(float) * (size_t)(MURMUR_LOOKBACK * st->K));
    for (int k = 0; k < st->K; k++) { st->es[k] = 1e-12f; st->xs[k] = 1e-12f; st->gain[k] = 1.0f; }
    st->xh_pos = 0; st->hold = 0; st->weight = 0.0f;
}

void vi_aec_set_reference_gain(MurmurEchoCanceller *st, float gain) {
    if (!(gain > MURMUR_MUTED_GAIN)) { st->playback_gain = 0.0f; return; }
    if (st->filter_gain > 0.0f) {
        float ratio = gain / st->filter_gain;
        if (ratio > 1.002f || ratio < 0.998f) murmur_speex_echo_scale_filter(st->echo, ratio);
    }
    st->filter_gain = gain;
    st->playback_gain = gain;
}

int vi_aec_latency(const MurmurEchoCanceller *st) { return 2 * st->N; }
int vi_aec_bins(const MurmurEchoCanceller *st) { return st->K; }
void vi_aec_get_erl(const MurmurEchoCanceller *st, float *erl) { memcpy(erl, st->erl, sizeof(float) * (size_t)st->K); }
void vi_aec_set_erl(MurmurEchoCanceller *st, const float *erl) {
    for (int k = 0; k < st->K; k++) {
        float v = erl[k];
        st->erl[k] = (v > 1e-9f && v <= MURMUR_ERL_MAX) ? v : MURMUR_ERL_INIT;
    }
}

/* smallft packed spectrum: [r0, r1, i1, r2, i2, ..., r(N/2)] for a length-2N transform. */
static float vi_bin_power(const float *s, int k, int K) {
    if (k == 0) return s[0] * s[0];
    if (k == K - 1) return s[2 * k - 1] * s[2 * k - 1];
    return s[2 * k - 1] * s[2 * k - 1] + s[2 * k] * s[2 * k];
}

static void vi_scale_bin(float *s, int k, int K, float g) {
    if (k == 0) { s[0] *= g; return; }
    s[2 * k - 1] *= g;
    if (k != K - 1) s[2 * k] *= g;
}

float vi_aec_process(MurmurEchoCanceller *st, const float *mic, const float *ref, float *out) {
    const int N = st->N, K = st->K;
    const int muted = st->playback_gain <= 0.0f;
    const float g2 = muted ? 0.0f : st->playback_gain * st->playback_gain;
    float ref_power = 0.0f;
    for (int i = 0; i < N; i++) {
        float r = muted ? 0.0f : ref[i];
        st->mi[i] = vi_to_s16(mic[i]);
        st->ri[i] = vi_to_s16(r);
        ref_power += r * r;
    }
    ref_power *= g2 / (float)N;
    const int ref_active = ref_power > MURMUR_REF_ACTIVE_POWER;

    /* 1. linear adaptive filter + speex residual echo suppression (adds one frame of latency) */
    speex_echo_cancellation(st->echo, st->mi, st->ri, st->eo);
    speex_preprocess_run(st->pre, st->eo);

    /* 2. magnitude echo-return suppressor on a 50%-overlap sqrt-Hann STFT (one more frame) */
    for (int i = 0; i < N; i++) {
        st->fe[i] = st->eprev[i] * st->win[i];
        float e = (float)st->eo[i] / 32768.0f;
        st->fe[N + i] = e * st->win[N + i];
        st->eprev[i] = e;
        st->fx[i] = st->xprev[i] * st->win[i];
        st->fx[N + i] = st->xdelay[i] * st->win[N + i]; /* reference delayed to the preprocess output */
        st->xprev[i] = st->xdelay[i];
        st->xdelay[i] = muted ? 0.0f : ref[i];
    }
    spx_fft(st->fft, st->fe, st->spec_e);
    spx_fft(st->fft, st->fx, st->spec_x);

    float *xh = st->xhist + st->xh_pos * K;
    float xs_max = 0.0f;
    for (int k = 0; k < K; k++) {
        xh[k] = vi_bin_power(st->spec_x, k, K);
        float xm = 0.0f;
        for (int j = 0; j < MURMUR_LOOKBACK; j++) { float v = st->xhist[j * K + k]; if (v > xm) xm = v; }
        xm *= g2; /* echo scales with the playback volume */
        st->xmax[k] = xm;
        float ep = vi_bin_power(st->spec_e, k, K);
        st->epow[k] = ep;
        st->es[k] = 0.6f * st->es[k] + 0.4f * ep;
        st->xs[k] = 0.6f * st->xs[k] + 0.4f * xm;
        if (st->xs[k] > xs_max) xs_max = st->xs[k];
    }
    st->xh_pos = (st->xh_pos + 1) % MURMUR_LOOKBACK;

    for (int k = 0; k < K; k++) {
        float xm = st->xmax[k], ep = st->epow[k];
        if (ref_active && st->xs[k] > 1e-3f * xs_max + 1e-14f) {
            /* Track the lower envelope of residual/reference power: drops fast in echo-only frames,
             * rises very slowly so near-end speech over music does not inflate it. */
            float r = st->es[k] / (st->xs[k] + 1e-14f);
            if (r < st->erl[k]) st->erl[k] = 0.7f * st->erl[k] + 0.3f * r;
            else st->erl[k] = 0.999f * st->erl[k] + 0.001f * r;
            if (st->erl[k] > MURMUR_ERL_MAX) st->erl[k] = MURMUR_ERL_MAX;
        }
        float residual = MURMUR_OVERSUBTRACT * st->erl[k] * xm;
        float g = 1.0f - residual / (ep + 1e-14f);
        if (g < MURMUR_GAIN_FLOOR) g = MURMUR_GAIN_FLOOR;
        st->gain[k] = (g < st->gain[k]) ? g : 0.5f * st->gain[k] + 0.5f * g;
        vi_scale_bin(st->spec_e, k, K, st->gain[k]);
    }
    spx_ifft(st->fft, st->spec_e, st->tmp);

    /* 3. crossfade between processed output and the equally delayed raw microphone */
    if (ref_active) st->hold = MURMUR_HOLD_FRAMES;
    else if (st->hold > 0) st->hold--;
    const float w0 = st->weight, w1 = st->hold > 0 ? 1.0f : 0.0f;
    for (int i = 0; i < N; i++) {
        float processed = st->ola[i] + st->tmp[i] * st->win[i];
        st->ola[i] = st->tmp[N + i] * st->win[N + i];
        float raw = st->rawdelay[i];
        float w = w0 + (w1 - w0) * ((float)(i + 1) / (float)N);
        out[i] = w * processed + (1.0f - w) * raw;
    }
    memmove(st->rawdelay, st->rawdelay + N, sizeof(float) * (size_t)N);
    memcpy(st->rawdelay + N, mic, sizeof(float) * (size_t)N);
    st->weight = w1;
    return w1;
}

struct MurmurResampler { SpeexResamplerState *st; };

MurmurResampler *vi_resampler_create(int in_rate, int out_rate) {
    int err = 0;
    SpeexResamplerState *s = speex_resampler_init(1, (spx_uint32_t)in_rate, (spx_uint32_t)out_rate, 5, &err);
    if (!s || err != 0) return NULL;
    MurmurResampler *r = (MurmurResampler *)calloc(1, sizeof(MurmurResampler));
    if (!r) { speex_resampler_destroy(s); return NULL; }
    r->st = s;
    return r;
}

void vi_resampler_destroy(MurmurResampler *r) {
    if (!r) return;
    speex_resampler_destroy(r->st);
    free(r);
}

int vi_resampler_process(MurmurResampler *r, const float *in, int in_len, float *out, int out_capacity) {
    int produced = 0;
    while (in_len > 0 && produced < out_capacity) {
        spx_uint32_t il = (spx_uint32_t)in_len, ol = (spx_uint32_t)(out_capacity - produced);
        speex_resampler_process_float(r->st, 0, in, &il, out + produced, &ol);
        if (il == 0 && ol == 0) break;
        in += il; in_len -= (int)il; produced += (int)ol;
    }
    return produced;
}

int vi_resampler_input_latency(MurmurResampler *r) { return speex_resampler_get_input_latency(r->st); }
