// SnoopStream's muxer: like "ffmpeg -i video -i audio1 -i audio2 -map ... -c copy out.mp4".

#include "SnoopMux.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/mathematics.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_INPUTS 16

void snoop_mux_free(char *p) { free(p); }

static char *make_error(const char *what, int code) {
    char reason[128] = {0};
    char buf[384];
    if (code < 0) av_strerror(code, reason, sizeof reason);
    snprintf(buf, sizeof buf, "%s%s%s", what, code < 0 ? ": " : "", reason);
    return strdup(buf);
}

typedef struct {
    AVFormatContext *ic;
    int *map;            // input stream -> output stream, or -1
    int64_t *last_dts;   // per input stream, in input time base
    AVPacket *pkt;       // next packet waiting to be written
    int has_pkt;
    int done;
} Input;

static int read_next(Input *in) {
    for (;;) {
        int r = av_read_frame(in->ic, in->pkt);
        if (r == AVERROR(EAGAIN)) continue;
        if (r < 0) { in->done = 1; in->has_pkt = 0; return r; }
        int si = in->pkt->stream_index;
        if (si < 0 || (unsigned)si >= in->ic->nb_streams || in->map[si] < 0) { av_packet_unref(in->pkt); continue; }
        if (in->pkt->dts == AV_NOPTS_VALUE && in->pkt->pts == AV_NOPTS_VALUE) { av_packet_unref(in->pkt); continue; }
        if (in->pkt->dts == AV_NOPTS_VALUE) in->pkt->dts = in->pkt->pts;
        if (in->pkt->pts == AV_NOPTS_VALUE) in->pkt->pts = in->pkt->dts;
        in->has_pkt = 1;
        return 0;
    }
}

char *snoop_mux(const char **inputs, int input_count, const char *out_path,
                snoop_progress_cb cb, void *ctx, volatile int *cancel) {
    Input in[MAX_INPUTS];
    AVFormatContext *oc = NULL;
    AVDictionary *mux_opts = NULL;
    char *err = NULL;
    int r = 0;
    int out_count = 0;
    int has_video = 0;
    int video_input = -1, video_stream = -1;
    int64_t start = INT64_MAX;   // earliest start of all inputs (microseconds)
    int64_t total = 0;
    double last_report = -1.0;

    memset(in, 0, sizeof in);
    av_log_set_level(AV_LOG_ERROR);
    if (input_count < 1 || input_count > MAX_INPUTS) return strdup("Wrong number of files to join");

    for (int i = 0; i < input_count; i++) {
        if ((r = avformat_open_input(&in[i].ic, inputs[i], NULL, NULL)) < 0) { err = make_error("Can't open a downloaded track", r); goto done; }
        if ((r = avformat_find_stream_info(in[i].ic, NULL)) < 0) { err = make_error("Can't read a downloaded track", r); goto done; }
        in[i].pkt = av_packet_alloc();
        in[i].map = calloc(in[i].ic->nb_streams, sizeof(int));
        in[i].last_dts = calloc(in[i].ic->nb_streams, sizeof(int64_t));
        if (!in[i].pkt || !in[i].map || !in[i].last_dts) { err = strdup("Out of memory"); goto done; }
        for (unsigned s = 0; s < in[i].ic->nb_streams; s++) { in[i].map[s] = -1; in[i].last_dts[s] = AV_NOPTS_VALUE; }
        if (in[i].ic->start_time != AV_NOPTS_VALUE && in[i].ic->start_time < start) start = in[i].ic->start_time;
        if (in[i].ic->duration > total) total = in[i].ic->duration;

        // Best video across all inputs (biggest picture)
        for (unsigned s = 0; s < in[i].ic->nb_streams; s++) {
            AVStream *st = in[i].ic->streams[s];
            if (st->codecpar->codec_type != AVMEDIA_TYPE_VIDEO || (st->disposition & AV_DISPOSITION_ATTACHED_PIC)) continue;
            int64_t area = (int64_t)st->codecpar->width * st->codecpar->height;
            int64_t best = video_input >= 0
                ? (int64_t)in[video_input].ic->streams[video_stream]->codecpar->width * in[video_input].ic->streams[video_stream]->codecpar->height
                : -1;
            if (area > best) { video_input = i; video_stream = (int)s; }
        }
    }
    if (start == INT64_MAX) start = 0;
    has_video = video_input >= 0;

    if ((r = avformat_alloc_output_context2(&oc, NULL, has_video ? "mp4" : "ipod", out_path)) < 0 || !oc) {
        err = make_error("Can't create the output file", r);
        goto done;
    }

    for (int i = 0; i < input_count; i++) {
        for (unsigned s = 0; s < in[i].ic->nb_streams; s++) {
            AVStream *ist = in[i].ic->streams[s];
            AVCodecParameters *par = ist->codecpar;
            int keep = 0;
            if (par->codec_type == AVMEDIA_TYPE_VIDEO) keep = (i == video_input && (int)s == video_stream);
            else if (par->codec_type == AVMEDIA_TYPE_AUDIO) keep = par->sample_rate > 0 || par->codec_id != AV_CODEC_ID_NONE;
            if (!keep) continue;
            AVStream *ost = avformat_new_stream(oc, NULL);
            if (!ost) { err = strdup("Out of memory"); goto done; }
            if ((r = avcodec_parameters_copy(ost->codecpar, par)) < 0) { err = make_error("Can't copy a stream", r); goto done; }
            ost->codecpar->codec_tag = 0;
            if (par->codec_id == AV_CODEC_ID_HEVC) ost->codecpar->codec_tag = MKTAG('h', 'v', 'c', '1');
            ost->time_base = ist->time_base;
            av_dict_copy(&ost->metadata, ist->metadata, 0);
            ost->disposition = ist->disposition;
            in[i].map[s] = out_count++;
        }
    }
    if (out_count == 0) { err = strdup("No audio or video found to join"); goto done; }

    if (!(oc->oformat->flags & AVFMT_NOFILE)) {
        if ((r = avio_open(&oc->pb, out_path, AVIO_FLAG_WRITE)) < 0) { err = make_error("Can't write the output file", r); goto done; }
    }
    av_dict_set(&mux_opts, "movflags", "+faststart", 0);
    r = avformat_write_header(oc, &mux_opts);
    av_dict_free(&mux_opts);
    if (r < 0) { err = make_error("Can't start the MP4", r); goto done; }

    for (int i = 0; i < input_count; i++) read_next(&in[i]);

    for (;;) {
        if (cancel && *cancel) { err = strdup("Cancelled"); break; }

        // Write whichever waiting packet comes first in time
        int pick = -1;
        int64_t pick_t = INT64_MAX;
        for (int i = 0; i < input_count; i++) {
            if (!in[i].has_pkt) continue;
            AVStream *st = in[i].ic->streams[in[i].pkt->stream_index];
            int64_t t = av_rescale_q(in[i].pkt->dts, st->time_base, AV_TIME_BASE_Q);
            if (t < pick_t) { pick_t = t; pick = i; }
        }
        if (pick < 0) break;

        Input *cur = &in[pick];
        AVPacket *pkt = cur->pkt;
        int si = pkt->stream_index;
        AVStream *ist = cur->ic->streams[si];
        AVStream *ost = oc->streams[cur->map[si]];

        int64_t off = av_rescale_q(start, AV_TIME_BASE_Q, ist->time_base);
        pkt->pts -= off;
        pkt->dts -= off;
        if (cur->last_dts[si] != AV_NOPTS_VALUE && pkt->dts <= cur->last_dts[si]) pkt->dts = cur->last_dts[si] + 1;
        if (pkt->pts < pkt->dts) pkt->pts = pkt->dts;
        cur->last_dts[si] = pkt->dts;

        if (cb && total > 0) {
            double f = (double)(pick_t - start) / (double)total;
            if (f >= 0 && f - last_report >= 0.005) { last_report = f; cb(ctx, f > 1.0 ? 1.0 : f); }
        }

        av_packet_rescale_ts(pkt, ist->time_base, ost->time_base);
        pkt->stream_index = cur->map[si];
        pkt->pos = -1;
        r = av_interleaved_write_frame(oc, pkt);  // also unrefs pkt
        cur->has_pkt = 0;
        if (r < 0) { err = make_error("Error writing the MP4", r); break; }
        read_next(cur);
    }

    if (!err) {
        if ((r = av_write_trailer(oc)) < 0) err = make_error("Can't finish the MP4", r);
        else if (cb) cb(ctx, 1.0);
    }

done:
    if (oc) {
        if (oc->pb && !(oc->oformat->flags & AVFMT_NOFILE)) avio_closep(&oc->pb);
        avformat_free_context(oc);
    }
    for (int i = 0; i < input_count && i < MAX_INPUTS; i++) {
        av_packet_free(&in[i].pkt);
        if (in[i].ic) avformat_close_input(&in[i].ic);
        free(in[i].map);
        free(in[i].last_dts);
    }
    return err;
}
