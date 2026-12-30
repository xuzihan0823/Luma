#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef struct LumaStitch LumaStitch;
typedef struct {
    int32_t width, height, position, added;
    bool prepended, changed, rejected, limit;
} LumaStep;

// One serial owner per session. Push and render borrow buffers only during the call.
// Selecting the previous generation discards the uncommitted frame.
LumaStitch *luma_stitch_create(int32_t width, int32_t height, int32_t length_limit, bool horizontal);
void luma_stitch_destroy(LumaStitch *session);
bool luma_stitch_push(LumaStitch *session, uint64_t base, uint64_t next,
                      const uint8_t *input, size_t length, size_t stride, bool bgra, LumaStep *result);
bool luma_stitch_render(LumaStitch *session, uint64_t generation,
                        uint8_t *rgba, size_t length, int32_t width, int32_t height);
// Finalizes a vertical session. On success the returned width * height * 4 RGBA
// bytes are immutable until destroy. Further pushes are rejected.
const uint8_t *luma_stitch_finish_vertical(LumaStitch *session, uint64_t generation,
                                          int32_t width, int32_t height);

// In-place 2x2 averaging of tightly packed premultiplied RGBA, rounding dimensions up.
bool luma_thumbnail_halve(uint8_t *pixels, size_t length, size_t width, size_t height);

// Premultiplied RGBA8 to PNG Sub-filtered straight-alpha scanlines.
// Input and output must be disjoint. Output needs one extra byte per row.
bool luma_png_rows(const uint8_t *input, size_t length, uint8_t *output, size_t capacity, size_t width);

// Finalized column-major RGBA stays immutable until destroy. Copy only a strip at a time.
const uint8_t *luma_stitch_finish_horizontal(LumaStitch *session, uint64_t generation,
                                            int32_t width, int32_t height);
bool luma_transpose_rows(const uint8_t *input, size_t length, size_t height, size_t top,
                         uint8_t *output, size_t capacity);
// Last successful preview, or NULL and zero. Neither buffer may overlap the other.
bool luma_stitch_preview(LumaStitch *session, uint64_t generation, uint8_t *rgba, size_t length,
                         size_t width, size_t height, const uint8_t *previous, size_t previous_length);
