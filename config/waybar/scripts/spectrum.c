#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { bands = 8, samples_per_band = 1000, float_bytes = 4 };

static double read_float(const unsigned char *bytes)
{
    uint32_t bits = (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8 |
                    (uint32_t)bytes[2] << 16 | (uint32_t)bytes[3] << 24;
    float value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static int level(double sum)
{
    if (!(sum > 0))
        return 0;
    // astats rounded its RMS metadata to six decimal places.
    double db = 20 * log10(sqrt(sum / samples_per_band));
    double scaled = (nearbyint(db * 1000000) / 1000000 + 60) / 14;
    if (scaled <= 0)
        return 0;
    return scaled >= 3 ? 3 : (int)scaled;
}

int main(void)
{
    _Static_assert(sizeof(float) == float_bytes, "PCM requires 32-bit floats");
    const char *dots[4][4] = {
        {"⣀", "⣠", "⣰", "⣸"}, {"⣄", "⣤", "⣴", "⣼"},
        {"⣆", "⣦", "⣶", "⣾"}, {"⣇", "⣧", "⣷", "⣿"},
    };
    unsigned char frame[samples_per_band][bands][float_bytes];
    size_t count;
    while ((count = fread(frame, sizeof(frame[0]), samples_per_band, stdin))) {
        double sums[bands] = {0};
        for (size_t i = 0; i < count; ++i) {
            for (int band = 0; band < bands; ++band) {
                double sample = read_float(frame[i][band]);
                sums[band] += sample * sample;
            }
        }
        for (int band = 0; band < bands; band += 2)
            fputs(dots[level(sums[band])][level(sums[band + 1])], stdout);
        puts("");
        if (fflush(stdout) == EOF)
            return 1;
    }
    return ferror(stdin) ? 1 : 0;
}
