#ifndef AS_OPUS_DECODER_BRIDGE_H
#define AS_OPUS_DECODER_BRIDGE_H

#include <stdint.h>

typedef struct ASOpusDecoder ASOpusDecoder;
// Zero means real EOF; a temporarily empty input must wait, not return zero.
typedef int (*ASOpusReadCallback)(void *context, unsigned char *buffer, int count);

ASOpusDecoder *ASOpusOpenStream(void *context, ASOpusReadCallback read, int *error);
ASOpusDecoder *ASOpusOpenFile(const char *path, int *error);
void ASOpusClose(ASOpusDecoder *decoder);
// Stereo float PCM at 48 kHz. Capacity and result are frames, never total floats.
int ASOpusReadStereo(ASOpusDecoder *decoder, float *pcm, int frame_capacity);
int64_t ASOpusTotalFrames(ASOpusDecoder *decoder);
int ASOpusSeek(ASOpusDecoder *decoder, int64_t frame);

#endif
