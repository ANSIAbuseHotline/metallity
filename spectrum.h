#ifndef TERMHOST_SPECTRUM_H
#define TERMHOST_SPECTRUM_H

#include <math.h>
#include <stddef.h>

enum { BandCount = 7 };
static const double bandFrequency[BandCount] = {63, 160, 400, 1000, 2500, 6250, 16000};
static const char *const bandLabel[BandCount] = {"63", "160", "400", "1k", "2.5k", "6.25k", "16k"};

typedef struct {
    double b0, a1, a2, decay;
    int available;
} BandFilter;

typedef struct {
    double z1, z2, peak;
} BandState;

static inline BandFilter bandFilter(double hz, double sampleRate)
{
    if (hz >= sampleRate / 2) return (BandFilter){0};
    const double omega = 6.283185307179586 * hz / sampleRate;
    const double alpha = sin(omega) / (2 * 1.15);
    return (BandFilter){
        .b0 = alpha / (1 + alpha),
        .a1 = -2 * cos(omega) / (1 + alpha),
        .a2 = (1 - alpha) / (1 + alpha),
        .decay = exp(-1 / (0.30 * sampleRate)),
        .available = 1,
    };
}

static inline void bandSample(const BandFilter *f, BandState *s, double input)
{
    const double scaled = f->b0 * input;
    const double output = scaled + s->z1;
    s->z1 = s->z2 - f->a1 * output;
    s->z2 = -scaled - f->a2 * output;
    const double peak = fabs(output);
    s->peak *= f->decay;
    if (peak > s->peak) s->peak = peak;
}
#endif
