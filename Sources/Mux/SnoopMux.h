#pragma once

typedef void (*snoop_progress_cb)(void *ctx, double fraction);

// Joins the video and audio from several downloaded files (MPEG-TS or MP4/fMP4)
// into one MP4 without re-encoding. The best video stream (from any input) and
// every audio stream are kept. Returns NULL on success, or an error message to
// free with snoop_mux_free. Set *cancel non-zero from another thread to stop.
char *snoop_mux(const char **inputs, int input_count, const char *out_path,
                snoop_progress_cb cb, void *ctx, volatile int *cancel);

void snoop_mux_free(char *p);
