/*
 * Murmur speaker-echo canceller.
 *
 * Removes what this Mac is playing (captured through a Core Audio process tap) from the microphone:
 *   SpeexDSP MDF linear adaptive filter -> SpeexDSP residual echo suppressor -> a per-bin
 *   magnitude echo-return model that converges in a few hundred milliseconds (covers the first
 *   seconds after launch while the linear filter is still adapting and tolerates small delay errors).
 * When the reference has been silent for a while the output crossfades back to the untouched
 * microphone signal (delayed by the same latency), so recordings without playback are unchanged.
 */
#ifndef MURMUR_AEC_H
#define MURMUR_AEC_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MurmurEchoCanceller MurmurEchoCanceller;
typedef struct MurmurResampler MurmurResampler;

/* frame_size and filter_length in samples at sample_rate. */
MurmurEchoCanceller *vi_aec_create(int frame_size, int filter_length, int sample_rate);
void vi_aec_destroy(MurmurEchoCanceller *st);
/* Starts a new recording: clears signal history but keeps the learned echo path. */
void vi_aec_begin(MurmurEchoCanceller *st);
/* Processes one frame. mic/ref/out hold frame_size floats in [-1, 1]; mic and ref share a timeline.
 * out lags the input by vi_aec_latency() samples. Returns the processed-output weight used (0..1). */
float vi_aec_process(MurmurEchoCanceller *st, const float *mic, const float *ref, float *out);
/* Playback volume (linear) applied after the tap. The reference stays at the tap's full level;
 * a volume change rescales the learned echo path instead. 0 (muted) makes the reference silent. */
void vi_aec_set_reference_gain(MurmurEchoCanceller *st, float gain);
int vi_aec_latency(const MurmurEchoCanceller *st);
int vi_aec_bins(const MurmurEchoCanceller *st);
/* Learned per-bin echo return, normalized to the volume-scaled reference (persist per output device). */
void vi_aec_get_erl(const MurmurEchoCanceller *st, float *erl);
void vi_aec_set_erl(MurmurEchoCanceller *st, const float *erl);

MurmurResampler *vi_resampler_create(int in_rate, int out_rate);
void vi_resampler_destroy(MurmurResampler *r);
/* Converts in_len input samples; returns the number written to out (at most out_capacity). */
int vi_resampler_process(MurmurResampler *r, const float *in, int in_len, float *out, int out_capacity);
/* Group delay in input samples. */
int vi_resampler_input_latency(MurmurResampler *r);

#ifdef __cplusplus
}
#endif
#endif
