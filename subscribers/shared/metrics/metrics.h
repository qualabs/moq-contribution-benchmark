#pragma once
#include <stdio.h>

FILE *open_metrics_file(const char *header);
FILE *open_audio_metrics_file(void);
void signal_ready(void);
