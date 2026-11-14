#include "include/OpusDecoderBridge.h"
#include <limits.h>
#include <opus/opusfile.h>

ASOpusDecoder *ASOpusOpenStream(void *context, ASOpusReadCallback read, int *error) {
    OpusFileCallbacks callbacks = { read, NULL, NULL, NULL };
    return (ASOpusDecoder *)op_open_callbacks(context, &callbacks, NULL, 0, error);
}

ASOpusDecoder *ASOpusOpenFile(const char *path, int *error) {
    return (ASOpusDecoder *)op_open_file(path, error);
}

void ASOpusClose(ASOpusDecoder *decoder) {
    if (decoder) op_free((OggOpusFile *)decoder);
}

int ASOpusReadStereo(ASOpusDecoder *decoder, float *pcm, int frame_capacity) {
    if (!decoder || !pcm || frame_capacity <= 0 || frame_capacity > INT_MAX / 2) return OP_EINVAL;
    // libopusfile handles channel mapping, chained links, pre-skip, output gain
    // and final granule trimming. Fixed stereo avoids caller buffer overruns
    // when the channel count changes between links.
    return op_read_float_stereo((OggOpusFile *)decoder, pcm, frame_capacity * 2);
}

int64_t ASOpusTotalFrames(ASOpusDecoder *decoder) {
    return decoder ? op_pcm_total((OggOpusFile *)decoder, -1) : -1;
}

int ASOpusSeek(ASOpusDecoder *decoder, int64_t frame) {
    return decoder ? op_pcm_seek((OggOpusFile *)decoder, frame) : OP_EINVAL;
}
