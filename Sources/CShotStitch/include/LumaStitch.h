#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef struct LumaStitch LumaStitch;
typedef struct {
    int32_t width, height, position, added;
    bool prepended, changed, rejected, limit;
} LumaStep;

// One serial owner per session. RGBA buffers are borrowed only during each call.
// Selecting the previous generation discards the uncommitted frame.
LumaStitch *luma_stitch_create(int32_t width, int32_t height, int32_t length_limit, bool horizontal);
void luma_stitch_destroy(LumaStitch *session);
bool luma_stitch_push(LumaStitch *session, uint64_t base, uint64_t next,
                      const uint8_t *rgba, size_t length, size_t stride, LumaStep *result);
bool luma_stitch_render(LumaStitch *session, uint64_t generation,
                        uint8_t *rgba, size_t length, int32_t width, int32_t height);
