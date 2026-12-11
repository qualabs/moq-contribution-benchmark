#pragma once
#include <gst/gst.h>
#include <stdint.h>
#include <stdio.h>

typedef struct {
    GAsyncQueue *queue;
    GThread     *thread;
    FILE        *file;
    uint32_t     ogg_seqno;
    int64_t      ogg_granule;
    gboolean     sps_written;
} DumpContext;

void video_dump_open(DumpContext *dump);
void video_dump_close(DumpContext *dump);
void video_dump_push_buffer(DumpContext *dump, GstBuffer *buf, GstPad *pad);

void audio_dump_open(DumpContext *dump);
void audio_dump_close(DumpContext *dump);
void audio_dump_push_buffer(DumpContext *dump, GstBuffer *buf);
