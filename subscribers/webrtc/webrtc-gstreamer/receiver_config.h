#pragma once
// What a lane asks of the receiver's RTP stack, read from the environment.
// Kept free of GStreamer so it can be built and tested on its own.

#include <stdbool.h>

// Unset variables keep the receiver as it always ran: no jitter buffer wait,
// no NACK, no reduced-size RTCP.
#define RECEIVER_DEFAULT_JITTER_BUFFER_MS 0u

typedef struct {
    unsigned jitter_buffer_ms;  // webrtcbin "latency"
    bool     nack;              // do-nack on video transceivers
    bool     rtcp_rsize;        // accept a=rtcp-rsize when the offer has it
} ReceiverConfig;

// Fills config from WEBRTC_JITTER_BUFFER_MS, WEBRTC_NACK and
// WEBRTC_RTCP_RSIZE. Returns false and names the variable in *bad_variable
// when one is set to something it cannot parse, so a lane never runs with a
// setting it did not ask for.
bool receiver_config_from_env(ReceiverConfig *config, const char **bad_variable);
