#include "sei.h"

#include <string.h>
#include <time.h>

#define NS_PER_SEC               1000000000ULL
#define NAL_TYPE_SEI             0x06
#define SEI_TYPE_USER_DATA_UNREG 0x05
#define SEI_UUID_SIZE            16
#define SEI_TIMESTAMP_DIGITS     16
#define SEI_SEQ_DIGITS           8
#define SEI_FRAME_TYPE_DIGITS    2
#define SEI_PAYLOAD_SIZE                                            \
    (SEI_UUID_SIZE + SEI_TIMESTAMP_DIGITS + SEI_SEQ_DIGITS +        \
     SEI_FRAME_TYPE_DIGITS)
#define SEI_HEADER_SIZE          3

static const uint8_t SEI_UUID[SEI_UUID_SIZE] = "benchmark-sei-ts";

uint64_t realtime_now_ns(void)
{
    struct timespec ts;

    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * NS_PER_SEC + (uint64_t)ts.tv_nsec;
}

static bool parse_hex(const uint8_t *digits, size_t count, uint64_t *out)
{
    uint64_t value = 0;

    for (size_t i = 0; i < count; i++) {
        uint8_t c = digits[i];

        value <<= 4;
        if (c >= '0' && c <= '9')
            value |= (uint64_t)(c - '0');
        else if (c >= 'a' && c <= 'f')
            value |= (uint64_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F')
            value |= (uint64_t)(c - 'A' + 10);
        else
            return false;
    }

    *out = value;
    return true;
}

static bool read_payload(const uint8_t *payload, SeiTimestamp *out)
{
    const uint8_t *cursor = payload + SEI_UUID_SIZE;
    uint64_t t0_ns;
    uint64_t frame_seq;
    uint64_t frame_type;

    if (!parse_hex(cursor, SEI_TIMESTAMP_DIGITS, &t0_ns))
        return false;
    cursor += SEI_TIMESTAMP_DIGITS;

    if (!parse_hex(cursor, SEI_SEQ_DIGITS, &frame_seq))
        return false;
    cursor += SEI_SEQ_DIGITS;

    if (!parse_hex(cursor, SEI_FRAME_TYPE_DIGITS, &frame_type))
        return false;

    out->t0_ns      = t0_ns;
    out->frame_seq  = (uint32_t)frame_seq;
    out->frame_type = (uint8_t)frame_type;
    return true;
}

static bool is_benchmark_sei(const uint8_t *nal, size_t available)
{
    return available >= SEI_HEADER_SIZE + SEI_PAYLOAD_SIZE &&
           (nal[0] & 0x1F) == NAL_TYPE_SEI &&
           nal[1] == SEI_TYPE_USER_DATA_UNREG &&
           nal[2] == SEI_PAYLOAD_SIZE &&
           memcmp(nal + SEI_HEADER_SIZE, SEI_UUID, SEI_UUID_SIZE) == 0;
}

static bool scan_annexb(const uint8_t *data, size_t size, SeiTimestamp *out)
{
    for (size_t i = 0; i + 3 < size; i++) {
        size_t nal;

        if (data[i] != 0x00 || data[i + 1] != 0x00)
            continue;

        if (data[i + 2] == 0x01)
            nal = i + 3;
        else if (data[i + 2] == 0x00 && data[i + 3] == 0x01)
            nal = i + 4;
        else
            continue;

        if (is_benchmark_sei(data + nal, size - nal))
            return read_payload(data + nal + SEI_HEADER_SIZE, out);
    }

    return false;
}

static bool scan_length_prefixed(const uint8_t *data, size_t size,
                                 SeiTimestamp *out)
{
    size_t i = 0;

    while (i + 4 <= size) {
        uint32_t nal_len = ((uint32_t)data[i] << 24) |
                           ((uint32_t)data[i + 1] << 16) |
                           ((uint32_t)data[i + 2] << 8) |
                           (uint32_t)data[i + 3];

        i += 4;
        if (nal_len == 0 || nal_len > size - i)
            break;

        if (is_benchmark_sei(data + i, nal_len))
            return read_payload(data + i + SEI_HEADER_SIZE, out);

        i += nal_len;
    }

    return false;
}

bool sei_scan(const uint8_t *data, size_t size, SeiTimestamp *out)
{
    if (!data || !out)
        return false;

    return scan_annexb(data, size, out) ||
           scan_length_prefixed(data, size, out);
}
