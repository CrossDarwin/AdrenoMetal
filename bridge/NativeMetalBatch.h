/* SPDX-License-Identifier: MIT */
#ifndef NATIVE_METAL_BATCH_H
#define NATIVE_METAL_BATCH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NmbEncoder NmbEncoder;

#define NMB_BATCH_VERSION 1u

enum NmbBatchOp {
    NMB_BATCH_OP_SET_PIPELINE = 1,
    NMB_BATCH_OP_SET_DEPTH_STENCIL = 2,
    NMB_BATCH_OP_SET_BUFFER = 3,
    NMB_BATCH_OP_SET_BUFFER_OFFSET = 4,
    NMB_BATCH_OP_SET_BYTES = 5,
    NMB_BATCH_OP_SET_TEXTURE = 6,
    NMB_BATCH_OP_SET_SAMPLER = 7,
    NMB_BATCH_OP_SET_VIEWPORT = 8,
    NMB_BATCH_OP_SET_SCISSOR = 9,
    NMB_BATCH_OP_SET_RASTER = 10,
    NMB_BATCH_OP_SET_STENCIL_REF = 11,
    NMB_BATCH_OP_SET_BLEND_COLOR = 12,
    NMB_BATCH_OP_SET_DEPTH_BIAS = 13,
    NMB_BATCH_OP_SET_DEPTH_CLIP = 14,
    NMB_BATCH_OP_DRAW = 15,
    NMB_BATCH_OP_DRAW_INDEXED = 16,
};

enum NmbBatchFlags {
    NMB_BATCH_FLAG_NONE = 0,
    /* SET_TEXTURE: d carries uint32_t IOSurface seed to apply before binding. */
    NMB_BATCH_FLAG_SURFACE_SEED = 1u << 0,
};

/* Fixed-width POD render command record shared across ObjC++ <-> Rust (arm64e PAC-safe:
 * opaque data handles only, never function pointers; zero-initialize before writing). */
typedef struct NmbBatchCmd {
    uint16_t op;
    uint8_t stage;
    uint8_t flags;
    uint32_t index;
    const void *handle;
    uint64_t a;
    uint64_t b;
    uint32_t c;
    uint32_t d;
    uint32_t e;
    uint32_t f;
} NmbBatchCmd;

#ifdef __cplusplus
static_assert(sizeof(NmbBatchCmd) == 48, "NmbBatchCmd size ABI");
static_assert(alignof(NmbBatchCmd) == 8, "NmbBatchCmd align ABI");
static_assert(offsetof(NmbBatchCmd, op) == 0, "NmbBatchCmd.op offset");
static_assert(offsetof(NmbBatchCmd, stage) == 2, "NmbBatchCmd.stage offset");
static_assert(offsetof(NmbBatchCmd, flags) == 3, "NmbBatchCmd.flags offset");
static_assert(offsetof(NmbBatchCmd, index) == 4, "NmbBatchCmd.index offset");
static_assert(offsetof(NmbBatchCmd, handle) == 8, "NmbBatchCmd.handle offset");
static_assert(offsetof(NmbBatchCmd, a) == 16, "NmbBatchCmd.a offset");
static_assert(offsetof(NmbBatchCmd, b) == 24, "NmbBatchCmd.b offset");
static_assert(offsetof(NmbBatchCmd, c) == 32, "NmbBatchCmd.c offset");
static_assert(offsetof(NmbBatchCmd, d) == 36, "NmbBatchCmd.d offset");
static_assert(offsetof(NmbBatchCmd, e) == 40, "NmbBatchCmd.e offset");
static_assert(offsetof(NmbBatchCmd, f) == 44, "NmbBatchCmd.f offset");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(NmbBatchCmd) == 48, "NmbBatchCmd size ABI");
_Static_assert(_Alignof(NmbBatchCmd) == 8, "NmbBatchCmd align ABI");
_Static_assert(offsetof(NmbBatchCmd, op) == 0, "NmbBatchCmd.op offset");
_Static_assert(offsetof(NmbBatchCmd, stage) == 2, "NmbBatchCmd.stage offset");
_Static_assert(offsetof(NmbBatchCmd, flags) == 3, "NmbBatchCmd.flags offset");
_Static_assert(offsetof(NmbBatchCmd, index) == 4, "NmbBatchCmd.index offset");
_Static_assert(offsetof(NmbBatchCmd, handle) == 8, "NmbBatchCmd.handle offset");
_Static_assert(offsetof(NmbBatchCmd, a) == 16, "NmbBatchCmd.a offset");
_Static_assert(offsetof(NmbBatchCmd, b) == 24, "NmbBatchCmd.b offset");
_Static_assert(offsetof(NmbBatchCmd, c) == 32, "NmbBatchCmd.c offset");
_Static_assert(offsetof(NmbBatchCmd, d) == 36, "NmbBatchCmd.d offset");
_Static_assert(offsetof(NmbBatchCmd, e) == 40, "NmbBatchCmd.e offset");
_Static_assert(offsetof(NmbBatchCmd, f) == 44, "NmbBatchCmd.f offset");
#endif

/* Pre-validates version, encoder kind, opcodes, flags, stages, required handles, and arena bounds
 * before executing any op (zero side effects on pre-validation failure). On valid batches, executes
 * ops sequentially with exact parity to per-op nmb_* calls (continuing after mid-batch runtime
 * failures without replaying earlier ops). Returns number of failed ops (0 on full success);
 * writes the first failing op index to *first_failed (when non-null) and restores its error text
 * into nmb_last_error(). */
uint32_t nmb_render_encode_batch(NmbEncoder *encoder, uint32_t version,
                                 const NmbBatchCmd *cmds, uint32_t count,
                                 const uint8_t *arena, size_t arena_len,
                                 uint32_t *first_failed);

#ifdef __cplusplus
}
#endif

#endif
