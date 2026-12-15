#include <complex.h>
#include <ladspa.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define ADMA_UNIQUE_ID 584201UL

/*
 * Block-processing geometry (Sec. 4.3 & Sec. 4.3.1, p. 35):
 *   2^8-sample (256) Hanning frames with 50% overlap (128-sample hop).
 *
 * [Implementation note] Each 256-sample frame is zero-padded to FFT_SIZE = 512
 * and H_L(omega) is windowed to a causal FIR_LEN = 225-tap impulse response so
 * linear convolution (256 + max delay + 225 - 1 <= 512) completes without
 * circular wrap-around or 375 Hz frame-edge discontinuities.
 */
#define FRAME_SIZE 256
#define HOP_SIZE   (FRAME_SIZE / 2)
#define FFT_SIZE   512
#define NUM_BINS   (FFT_SIZE / 2 + 1)
#define FIR_LEN    225
#define FIR_HALF   (FIR_LEN / 2)

enum {
    PORT_IN_FRONT = 0, /* Front microphone x_1(t), reference at theta = 0 deg */
    PORT_IN_BACK,      /* Back microphone  x_2(t) */
    PORT_OUT,          /* Mono beamformer output y(t) */
    PORT_SPACING_M,    /* Inter-microphone distance delta [m] */
    PORT_TEMP_C,       /* Air temperature vartheta [deg C] */
    PORT_MU,           /* NLMS step-size mu */
    PORT_DELTA,        /* NLMS regularization parameter Delta */
    PORT_COUNT
};

typedef struct {
    unsigned long sample_rate;

    const LADSPA_Data *in_front;
    const LADSPA_Data *in_back;
    LADSPA_Data *out;
    const LADSPA_Data *ctrl_spacing_m;
    const LADSPA_Data *ctrl_temp_c;
    const LADSPA_Data *ctrl_mu;
    const LADSPA_Data *ctrl_delta;

    float win[FRAME_SIZE];         /* Periodic Hanning window (Sec. 4.3) */
    float complex delay[NUM_BINS]; /* exp(-j * omega * tau_0) (Eq. 2.1, 4.1-4.2) */
    float complex hl[NUM_BINS];    /* Causal linear-phase H_L(omega) (Eq. 4.10) */
    float beta[NUM_BINS];          /* Real per-bin steering coeff. (Eq. 4.8) */

    float in_f[FRAME_SIZE];
    float in_b[FRAME_SIZE];
    float ola[FFT_SIZE];
    float out_fifo[HOP_SIZE];
    int pos;

    float complex xf[FFT_SIZE];
    float complex xb[FFT_SIZE];

    float last_spacing_m;
    float last_temp_c;
} ADMA;

static inline float clamp_ctrl(const LADSPA_Data *p, float def, float lo, float hi) {
    float v = p ? (float)(*p) : def;
    if (!(v >= lo)) return lo;
    return (v > hi) ? hi : v;
}

static inline float mag2(float complex z) {
    float r = crealf(z), im = cimagf(z);
    return r * r + im * im;
}

/* Radix-2 FFT with MATLAB scaling (unnormalized forward, 1/N inverse) */
static void fft(float complex *x, int inverse) {
    for (int i = 1, j = 0; i < FFT_SIZE; i++) {
        int bit = FFT_SIZE >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            float complex t = x[i];
            x[i] = x[j];
            x[j] = t;
        }
    }

    double sign = inverse ? 1.0 : -1.0;
    for (int len = 2; len <= FFT_SIZE; len <<= 1) {
        double ang = sign * (2.0 * M_PI / (double)len);
        double complex wlen = cos(ang) + I * sin(ang);
        int half = len >> 1;

        for (int i = 0; i < FFT_SIZE; i += len) {
            double complex w = 1.0;
            for (int j = 0; j < half; j++) {
                float complex u = x[i + j];
                float complex v = x[i + j + half] * (float complex)w;
                x[i + j]        = u + v;
                x[i + j + half] = u - v;
                w *= wlen;
            }
        }
    }

    if (inverse) {
        float inv_n = 1.0f / (float)FFT_SIZE;
        for (int i = 0; i < FFT_SIZE; i++) x[i] *= inv_n;
    }
}

static void update_tables(ADMA *p, float spacing_m, float temp_c) {
    /* Eq. 5.2 (p. 40): approximate speed of sound in dry air [m/s] */
    double c = 331.3 + 0.606 * (double)temp_c;
    /* Sec. 2.2 (p. 4): end-fire delay tau_0 = delta / c */
    double tau0 = (double)spacing_m / c;
    /* Eq. 4.9 (p. 16): equalization cut-off frequency omega_c = pi / (2 * tau_0) */
    double omega_c = M_PI / (2.0 * tau0);
    double df = (double)p->sample_rate / (double)FFT_SIZE;

    /* Reuse scratch buffers p->xf / p->xb to design the causal FIR of H_L(omega) */
    p->delay[0] = 1.0f;
    p->xf[0] = 0.0f; /* Sec. 4.3.1 (p. 35): zero DC bin where Eq. 4.10 diverges */

    for (int k = 1; k < NUM_BINS; k++) {
        double freq = (double)k * df;
        double omega = 2.0 * M_PI * freq;
        double phase = -omega * tau0;

        /* Eq. 2.1, 4.1 & 4.2: fixed propagation delay exp(-j * omega * tau_0) */
        p->delay[k] = (float)cos(phase) + I * (float)sin(phase);

        /* Eq. 4.10 & Sec. 4.1.1 (p. 16): ideal H_L(omega), suppressing f < 100 Hz */
        float g;
        if (freq < 100.0) {
            g = 0.0f;
        } else if (omega <= omega_c) {
            g = (float)(0.5 / sin(omega * tau0));
        } else {
            g = 0.5f;
        }

        p->xf[k] = g;
        if (k < FFT_SIZE / 2) {
            p->xf[FFT_SIZE - k] = g;
        }
    }

    /* Convert ideal zero-phase H_L(omega) into a causal 225-tap linear-phase FIR */
    fft(p->xf, 1);
    memset(p->xb, 0, sizeof(p->xb));
    for (int n = 0; n < FIR_LEN; n++) {
        int src = (n - FIR_HALF + FFT_SIZE) & (FFT_SIZE - 1);
        float w = (float)(0.5 * (1.0 - cos(2.0 * M_PI * (double)n / (double)(FIR_LEN - 1))));
        p->xb[n] = crealf(p->xf[src]) * w;
    }
    fft(p->xb, 0);

    for (int k = 0; k < NUM_BINS; k++) {
        p->hl[k] = p->xb[k];
    }

    p->last_spacing_m = spacing_m;
    p->last_temp_c = temp_c;
}

static void process_block(ADMA *p, float mu, float delta) {
    /* Sec. 4.3 (p. 35): Hanning window on 256-sample frame, zero-padded to 512 */
    for (int n = 0; n < FRAME_SIZE; n++) {
        float w = p->win[n];
        p->xf[n] = p->in_f[n] * w;
        p->xb[n] = p->in_b[n] * w;
    }
    memset(p->xf + FRAME_SIZE, 0, (FFT_SIZE - FRAME_SIZE) * sizeof(float complex));
    memset(p->xb + FRAME_SIZE, 0, (FFT_SIZE - FRAME_SIZE) * sizeof(float complex));

    fft(p->xf, 0);
    fft(p->xb, 0);

    for (int k = 0; k < NUM_BINS; k++) {
        float complex x1 = p->xf[k];
        float complex x2 = p->xb[k];
        float complex d  = p->delay[k];

        /* Eq. 4.1 & 4.2 (p. 14): forward- and backward-facing cardioids */
        float complex cf = x1 - d * x2;
        float complex cb = x2 - d * x1;

        /* Eq. 4.3 & 4.5 (p. 15): adaptive combination before H_L(omega) */
        float beta = p->beta[k];
        float complex e = cf - beta * cb;

        /* Eq. 4.8 (p. 16) & Sec. 6.3.2 (p. 48): per-bin 1-tap NLMS, beta in [0, 1] */
        if (mu > 0.0f) {
            float power = mag2(cb);
            float cross = crealf(e) * crealf(cb) + cimagf(e) * cimagf(cb);
            beta += mu * (cross / (power + delta));
            if (!(beta >= 0.0f)) beta = 0.0f;
            else if (beta > 1.0f) beta = 1.0f;
            p->beta[k] = beta;
        }

        /* Eq. 4.3 & 4.10 (p. 15-16): apply compensation filter H_L(omega) */
        float complex yk = e * p->hl[k];
        if (k == 0 || k == FFT_SIZE / 2) {
            p->xf[k] = crealf(yk);
        } else {
            p->xf[k] = yk;
            p->xf[FFT_SIZE - k] = conjf(yk);
        }
    }

    fft(p->xf, 1);

    /* Sec. 4.3 (p. 35): linear overlap-add, advancing by HOP_SIZE = 128 samples */
    for (int n = 0; n < FFT_SIZE; n++) {
        p->ola[n] += crealf(p->xf[n]);
    }
    memcpy(p->out_fifo, p->ola, HOP_SIZE * sizeof(float));
    memmove(p->ola, p->ola + HOP_SIZE, (FFT_SIZE - HOP_SIZE) * sizeof(float));
    memset(p->ola + (FFT_SIZE - HOP_SIZE), 0, HOP_SIZE * sizeof(float));
}

static void adma_activate(LADSPA_Handle instance) {
    ADMA *p = (ADMA *)instance;
    if (!p) return;
    memset(p->beta, 0, sizeof(p->beta));
    memset(p->in_f, 0, sizeof(p->in_f));
    memset(p->in_b, 0, sizeof(p->in_b));
    memset(p->ola, 0, sizeof(p->ola));
    memset(p->out_fifo, 0, sizeof(p->out_fifo));
    p->pos = 0;
}

static LADSPA_Handle adma_instantiate(const LADSPA_Descriptor *descriptor,
                                      unsigned long sample_rate) {
    (void)descriptor;
    if (sample_rate == 0) return NULL;

    ADMA *p = (ADMA *)calloc(1, sizeof(ADMA));
    if (!p) return NULL;

    p->sample_rate = sample_rate;
    /* Sec. 4.3 (p. 35): periodic Hanning window (w[n] + w[n + 128] == 1) */
    for (int n = 0; n < FRAME_SIZE; n++) {
        p->win[n] = (float)(0.5 * (1.0 - cos(2.0 * M_PI * (double)n / (double)FRAME_SIZE)));
    }

    p->last_spacing_m = -1.0f;
    p->last_temp_c = -1000.0f;
    return (LADSPA_Handle)p;
}

static void adma_connect_port(LADSPA_Handle instance,
                              unsigned long port,
                              LADSPA_Data *data_location) {
    ADMA *p = (ADMA *)instance;
    switch (port) {
        case PORT_IN_FRONT:  p->in_front = data_location; break;
        case PORT_IN_BACK:   p->in_back = data_location; break;
        case PORT_OUT:       p->out = data_location; break;
        case PORT_SPACING_M: p->ctrl_spacing_m = data_location; break;
        case PORT_TEMP_C:    p->ctrl_temp_c = data_location; break;
        case PORT_MU:        p->ctrl_mu = data_location; break;
        case PORT_DELTA:     p->ctrl_delta = data_location; break;
        default: break;
    }
}

static void adma_run(LADSPA_Handle instance, unsigned long sample_count) {
    ADMA *p = (ADMA *)instance;
    if (!p || !p->in_front || !p->in_back || !p->out) return;

    /* Thesis defaults: delta = 0.02 m, vartheta = 24 C, mu = 0.6, Delta = 1e-4 */
    float spacing_m = clamp_ctrl(p->ctrl_spacing_m, 0.02f, 0.005f, 0.065f);
    float temp_c    = clamp_ctrl(p->ctrl_temp_c,    24.0f, 0.0f,   48.0f);
    float mu        = clamp_ctrl(p->ctrl_mu,        0.6f,  0.0f,   1.2f);
    float delta     = clamp_ctrl(p->ctrl_delta,     1e-4f, 1e-7f,  1e-1f);

    if (spacing_m != p->last_spacing_m || temp_c != p->last_temp_c) {
        update_tables(p, spacing_m, temp_c);
    }

    for (unsigned long i = 0; i < sample_count; i++) {
        p->in_f[HOP_SIZE + p->pos] = p->in_front[i];
        p->in_b[HOP_SIZE + p->pos] = p->in_back[i];
        p->out[i] = p->out_fifo[p->pos];

        if (++p->pos == HOP_SIZE) {
            process_block(p, mu, delta);
            memcpy(p->in_f, p->in_f + HOP_SIZE, HOP_SIZE * sizeof(float));
            memcpy(p->in_b, p->in_b + HOP_SIZE, HOP_SIZE * sizeof(float));
            p->pos = 0;
        }
    }
}

static void adma_cleanup(LADSPA_Handle instance) {
    free(instance);
}

static const LADSPA_PortDescriptor g_port_descriptors[PORT_COUNT] = {
    LADSPA_PORT_INPUT  | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT  | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL
};

static const char * const g_port_names[PORT_COUNT] = {
    "in_front",
    "in_back",
    "out_mono",
    "spacing_m",
    "temp_c",
    "mu",
    "delta"
};

/* Hints align defaults with thesis values: 0.02 m, 24 C, 0.6, 1e-4 */
static const LADSPA_PortRangeHint g_port_hints[PORT_COUNT] = {
    { 0, 0.0f, 0.0f },
    { 0, 0.0f, 0.0f },
    { 0, 0.0f, 0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,    0.005f, 0.065f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, 0.0f,   48.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, 0.0f,   1.2f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_LOGARITHMIC | LADSPA_HINT_DEFAULT_MIDDLE, 1e-7f, 1e-1f }
};

static const LADSPA_Descriptor g_descriptor = {
    .UniqueID        = ADMA_UNIQUE_ID,
    .Label           = "adma_first_order",
    .Properties      = LADSPA_PROPERTY_HARD_RT_CAPABLE,
    .Name            = "First-Order ADMA Beamformer",
    .Maker           = "Based on E. Messner (TU Graz, 2013)",
    .Copyright       = "None",
    .PortCount       = PORT_COUNT,
    .PortDescriptors = g_port_descriptors,
    .PortNames       = g_port_names,
    .PortRangeHints  = g_port_hints,
    .instantiate     = adma_instantiate,
    .connect_port    = adma_connect_port,
    .activate        = adma_activate,
    .run             = adma_run,
    .cleanup         = adma_cleanup
};

const LADSPA_Descriptor *ladspa_descriptor(unsigned long index) {
    return (index == 0) ? &g_descriptor : NULL;
}
