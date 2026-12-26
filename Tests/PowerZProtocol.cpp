#include "../powerz/km003c.hpp"
#include <cassert>
#include <initializer_list>
#include <cstdio>
#include <cstring>

int main() {
    // Received KM003C ADC packet with a four-byte firmware trailer.
    uint8_t p[64] = {0x41,0,0x80,2, 1,0,0,0x0b, 0x41,0x77,0x84,0, 0xe6,0x86,0xd2,0xff,
        0x9f,0x77,0x84,0, 0x76,0x96,0xd2,0xff, 0x1c,0x74,0x84,0, 0x54,0xb7,0xd2,0xff,
        0x4b,0x0e,0,0, 7,0x40,0,0, 0,0,0x52,0x7d, 0,0x80,0x65,6};
    km003c::Reading r{};
    assert(km003c::parse(p, 52, r));
    assert(r.microvolts == 8681281 && r.microamps == 2980122);
    assert(r.averageMicrovolts == 8680476 && r.averageMicroamps == 2967724);
    for (int n=0; n<52; ++n) assert(!km003c::parse(p, n, r));
    for (int offset: {0, 4, 6, 7}) {
        const auto old=p[offset]; p[offset]=0xff;
        assert(!km003c::parse(p, 52, r));
        p[offset]=old;
    }
    p[7]=10; assert(km003c::parse(p, 48, r));
    std::memset(p+12, 0, 4); p[12]=1;
    assert(km003c::parse(p, 48, r) && r.microamps == -1);
    p[15]=0x80;
    assert(!km003c::parse(p, 48, r));
    std::memset(p+8, 0, 24);
    assert(km003c::parse(p, 48, r) && !r.microamps && !r.microvolts);
    std::puts("PASS KM003C ADC request, signed current, lengths, headers, zero and overflow");
}
