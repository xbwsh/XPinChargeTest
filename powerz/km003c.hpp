#pragma once
#include <cstddef>
#include <cstdint>

namespace km003c {
constexpr uint16_t vendor = 0x5FC9, product = 0x0063;
// CMD_GET_DATA (12), control attribute ATT_ADC (1). No setup, PD or reset writes.
constexpr uint8_t request[] = {0x0c, 0x00, 0x02, 0x00};

struct Reading {
    int32_t microvolts, microamps, averageMicrovolts, averageMicroamps;
};

inline uint32_t little32(const uint8_t *p) {
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}

// The two headers are 4 bytes each. KM003C returns 40 bytes of ADC fields
// plus, on some firmware, a trailing word. Never guess offsets in an error reply.
inline bool parse(const uint8_t *p, size_t length, Reading &out) {
    if (!p || length < 48 || length > 64 || p[0] != 0x41) return false; // CMD_PUT_DATA
    const auto header = little32(p + 4);
    const size_t payload = header >> 22;
    if ((header & 0x3fffff) != 1 || payload < 40 || payload + 8 > length) return false;
    auto signedValue = [&](size_t offset) -> int64_t {
        auto x = little32(p + offset);
        return x <= INT32_MAX ? int64_t(x) : int64_t(x) - (int64_t(1) << 32);
    };
    // Match the supplied reader's direction. Reverse current stays negative.
    const auto v = signedValue(8), i = -signedValue(12);
    const auto avgV = signedValue(24), avgI = -signedValue(28);
    auto plausible = [](int64_t volts, int64_t amps) {
        return volts >= 0 && volts <= 60000000 && amps >= -20000000 && amps <= 20000000;
    };
    if (!plausible(v, i) || !plausible(avgV, avgI)) return false;
    out = {int32_t(v), int32_t(i), int32_t(avgV), int32_t(avgI)};
    return true;
}
}
