#include <cassert>
#include <string>
// SPDX-License-Identifier: MIT
// Deterministic ASan+UBSan host unit tests for M4.8 3D & M7 Wave 1 in NativeBridgeMetalFrontend.mm:
//   - 3D-1: setDepthClipMode: forwarding + feDedup + invalid enum refusal
//   - 3D-2 (GAP-2): setColorStoreAction:atIndex: / setDepthStoreAction: / setStencilStoreAction:
//     + MTLStoreActionUnknown deferred SingleSampleCopy + S5 slot-index fix (slot 1 with slot 0 nil)
//   - 3D-3 (GAP-3 + GAP-1): supportsFeatureSet:10000..10005 + honestSamplesEnabled override
//   - 3D-5 (GAP-5): waitUntilScheduled GPU completion wait for non-WS IOSurface CBs without blocking on _handlers
//   - GAP-4 Tier 4A: intra-process MTLSharedEventHandle export/import + dealloc weak invalidation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>
#include <unistd.h>
#include "../NativeBridgeMetalFrontend.h"
#include "NativeMetalObjects.h"

struct NmbDevice { int dummy; };
struct NmbBuffer { void *ptr = nullptr; uint64_t len = 0; void (*release)(void *, void *, uint64_t) = nullptr; void *ctx = nullptr; };
struct NmbTexture { NmbTextureDescriptor desc = {}; uint64_t size = 4096; };
struct NmbQueue { int dummy; };
struct NmbEncoder { NmbCommandBuffer *cb = nullptr; bool is_blit = false; };
struct NmbEvent { std::atomic<uint64_t> val{0}; };
struct NmbCommandBuffer {
    std::atomic<uint64_t> status{MTLCommandBufferStatusNotEnqueued};
    bool native_pres = false;
    void (*on_sched)(void *) = nullptr; void *on_sched_ctx = nullptr;
    void (*on_comp)(void *) = nullptr; void *on_comp_ctx = nullptr;
};

static std::mutex gRecLock;
static std::vector<uint64_t> gDepthClipModes;
static std::vector<std::pair<uint32_t, uint64_t>> gColorStoreActions;
static std::vector<uint64_t> gDepthStoreActions;
static std::vector<uint64_t> gStencilStoreActions;
static std::atomic<uint32_t> gBlitEncoders{0};
static std::atomic<uint32_t> gBlitCopies{0};
static std::atomic<uint32_t> gWaitCalls{0};
static std::atomic<uint32_t> gWaitScheduledCalls{0};
static std::atomic<uint32_t> gPassResolveTexNonNull{0};
static std::atomic<uint32_t> gMissingCalls{0};
static std::atomic<uint32_t> gSeedSourceRegistrations{0};
static NmbSurfaceSeedFn gLastSeedFn = nullptr;
static const void *gLastSeedCtx = nullptr;
static std::atomic<uint32_t> gReplaceCalls{0};
static std::atomic<uint32_t> gSeedDuringReplace{0};
static const char *gLastErr = "mock error";

static void onMissing(const char *cls, const char *sel) {
    (void)cls; (void)sel;
    gMissingCalls.fetch_add(1, std::memory_order_relaxed);
}

static bool mockMacFamily() {
    const char *v = getenv("METAL2VULKAN_MAC_FAMILY");
    return !v || strcmp(v, "0") != 0;
}


struct RecordedBatch { uint32_t version = 0; std::vector<NmbBatchCmd> cmds; std::vector<uint8_t> arena; };
static std::vector<RecordedBatch> gBatches;
static std::vector<std::string> gOrder;
static std::atomic<uint32_t> gLegacySetCalls{0};
static std::atomic<uint32_t> gFailNextBatch{0};
static std::atomic<bool> gTriggerInlineSchedule{false};
extern "C" {
NmbArgumentEncoder *nmb_device_new_argument_encoder(const NmbDevice *, const struct NmbArgumentDescriptor *, size_t) { return nullptr; }

bool nmb_device_copy_split(const NmbDevice *, uint64_t[4]) { return false; }

NmbDevice *nmb_device_open_with_worker_start(const char *loader, const char *cache, void (*)(void)) { return nmb_device_open(loader, cache); }
NmbArgumentEncoder *nmb_function_new_argument_encoder(const NmbFunction *, uint64_t) { return nullptr; }
void nmb_argument_encoder_release(NmbArgumentEncoder *) {}
uint64_t nmb_argument_encoder_encoded_length(const NmbArgumentEncoder *) { return 0; }
uint64_t nmb_argument_encoder_alignment(const NmbArgumentEncoder *) { return 8; }
bool nmb_argument_encoder_set_argument_buffer(NmbArgumentEncoder *, const NmbBuffer *, uint64_t) { return false; }
bool nmb_argument_encoder_set_buffer(NmbArgumentEncoder *, const NmbBuffer *, uint64_t, uint64_t) { return false; }
bool nmb_argument_encoder_set_texture(NmbArgumentEncoder *, const NmbTexture *, uint64_t) { return false; }
bool nmb_argument_encoder_set_sampler(NmbArgumentEncoder *, const NmbSampler *, uint64_t) { return false; }
void *nmb_argument_encoder_constant_data(const NmbArgumentEncoder *, uint64_t) { return nullptr; }

uint32_t nmb_render_encode_batch(NmbEncoder *, uint32_t version, const NmbBatchCmd *cmds, uint32_t count,
                                 const uint8_t *arena, size_t arena_len, uint32_t *first_failed) {
    if (first_failed) *first_failed = 0;
    std::lock_guard<std::mutex> lock(gRecLock);
    RecordedBatch rec; rec.version = version;
    if (cmds && count) rec.cmds.assign(cmds, cmds + count);
    if (arena && arena_len) rec.arena.assign(arena, arena + arena_len);
    gBatches.push_back(std::move(rec));
    gOrder.push_back("batch:" + std::to_string(count));
    if (gFailNextBatch.exchange(0)) {
        if (first_failed) *first_failed = count > 1 ? 1 : 0;
        return 1;
    }
    return 0;
}

const char *nmb_last_error(void) { return gLastErr; }
const char *nmb_runtime_build(void) { return "mock-m48-wave1"; }
NmbDevice *nmb_device_open(const char *, const char *) { return new NmbDevice{1}; }
void nmb_device_release(NmbDevice *d) { delete d; }
size_t nmb_device_name(const NmbDevice *, char *out, size_t size) {
    if (out && size) strlcpy(out, "MockAdreno740", size);
    return strlen("MockAdreno740");
}
uint64_t nmb_device_max_buffer_length(const NmbDevice *) { return 1ull << 30; }
bool nmb_device_work_stats(const NmbDevice *, uint64_t out[10]) { memset(out, 0, 10 * sizeof(uint64_t)); return true; }
bool nmb_device_shader_cache_detail(const NmbDevice *, uint64_t out[24]) { memset(out, 0, 24 * sizeof(uint64_t)); return true; }
bool nmb_device_texture_counts(const NmbDevice *, uint64_t out[8]) { memset(out, 0, 8 * sizeof(uint64_t)); return true; }
bool nmb_device_flow_counts(const NmbDevice *, uint64_t out[8]) { memset(out, 0, 8 * sizeof(uint64_t)); return true; }
bool nmb_device_runtime_metrics(const NmbDevice *, uint64_t *) { return false; }
bool nmb_device_runtime_metrics_v3(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_pf_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_pf_exec_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_im_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_im_top16(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_ic3_detail(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_set_phase1_turnip_hooks(const NmbDevice *, void (*)(const void *), void (*)(uint64_t)) { return true; }
bool nmb_device_set_turnip_store_dontcare_hook(const NmbDevice *, void (*)(void *, uint32_t, bool, bool)) { return true; }
bool nmb_device_set_turnip_surface_gen_hook(const NmbDevice *, uint64_t (*)(uint64_t)) { return true; }
bool nmb_buffer_set_surface_seed_source(NmbBuffer *, NmbSurfaceSeedFn fn, const void *ctx) {
    gSeedSourceRegistrations.fetch_add(1);
    gLastSeedFn = fn;
    gLastSeedCtx = ctx;
    return true;
}
bool nmb_device_phase1_m47_stats(const NmbDevice *, uint64_t *out, uint32_t cap, uint32_t *w) {
    if (out && cap >= 6) memset(out, 0, 6 * sizeof(uint64_t));
    if (w) *w = (out && cap >= 6) ? 6 : 0;
    return out && cap >= 6;
}
bool nmb_device_set_darwin_submit_manifest(const NmbDevice *, bool) { return true; }
uint64_t nmb_device_purge(const NmbDevice *, uint32_t, uint64_t) { return 0; }
uint64_t nmb_device_purge_pending(const NmbDevice *) { return 0; }
bool nmb_device_purge_counts(const NmbDevice *, uint64_t out[16]) { memset(out, 0, 16 * sizeof(uint64_t)); return true; }
bool nmb_device_trim_kept_memory(const NmbDevice *) { return true; }
void nmb_gpu_diagnostic_hook(void (*)(uint32_t, uint64_t, uint64_t, uint64_t)) {}
void nmb_command_buffer_set_obs5_context(const NmbCommandBuffer *, uint32_t, uint32_t) {}
size_t nmb_allocation_sites(uint64_t *, size_t) { return 0; }
uint64_t nmb_purge_age_ms(void) { return 5000; }
bool nmb_device_shader_cache_stats(const NmbDevice *, struct NmbShaderCacheStats *out) { if (out) memset(out, 0, sizeof(*out)); return true; }
bool nmb_command_buffer_enqueue(NmbCommandBuffer *) { return true; }
bool nmb_command_buffer_wait_scheduled(NmbCommandBuffer *) { gWaitScheduledCalls.fetch_add(1); return true; }
int nmb_command_buffer_wait(NmbCommandBuffer *, uint64_t) { gWaitCalls.fetch_add(1); return 0; }
bool nmb_command_buffer_native_presentation(const NmbCommandBuffer *cb) {
    if (cb) const_cast<NmbCommandBuffer *>(cb)->native_pres = true;
    return true;
}

static const struct { const char *name; uint32_t kind; } kSelectors[] = {
    {"readWriteTextureSupport", NMB_ANSWER_COUNT},
    {"supportsTexture2DMultisampleArray", NMB_ANSWER_FLAG},
    {"supportsTextureSampleCount:", NMB_ANSWER_FLAG_ARG},
    {"supportsFamily:", NMB_ANSWER_FLAG_ARG},
};
const char *nmb_device_answer_selector(size_t index, uint32_t *kind) {
    if (index >= sizeof(kSelectors) / sizeof(kSelectors[0])) return nullptr;
    if (kind) *kind = kSelectors[index].kind;
    return kSelectors[index].name;
}
bool nmb_device_answer(const NmbDevice *, const char *selector, uint64_t arg, uint64_t *out) {
    if (!selector || !out) return false;
    if (!strcmp(selector, "readWriteTextureSupport")) { *out = MTLReadWriteTextureTier2; return true; }
    if (!strcmp(selector, "supportsTexture2DMultisampleArray")) { *out = 1; return true; }
    if (!strcmp(selector, "supportsTextureSampleCount:")) { *out = (arg == 1 || arg == 2 || arg == 4) ? 1 : 0; return true; }
    if (!strcmp(selector, "supportsFamily:")) {
        bool ok = (arg == 1001 || arg == 1002 || arg == 1003 || arg == 3001 || arg == 3002);
        if (mockMacFamily() && (arg == 2001 || arg == 2002 || arg == 3003)) ok = true;
        *out = ok ? 1 : 0;
        return true;
    }
    return false;
}

NmbBuffer *nmb_buffer_new(NmbDevice *, uint64_t length, uint64_t, const void *) {
    auto *b = new NmbBuffer(); b->ptr = calloc(1, (size_t)(length ? length : 16)); b->len = length; return b;
}
NmbBuffer *nmb_buffer_new_no_copy(NmbDevice *, void *ptr, uint64_t length, uint64_t) {
    auto *b = new NmbBuffer(); b->ptr = ptr; b->len = length; return b;
}
NmbBuffer *nmb_buffer_new_no_copy_releasing(NmbDevice *, void *ptr, uint64_t length, uint64_t,
                                            void (*release)(void *, void *, uint64_t), void *ctx) {
    auto *b = new NmbBuffer(); b->ptr = ptr; b->len = length; b->release = release; b->ctx = ctx; return b;
}
void nmb_buffer_release(NmbBuffer *b) { if (!b) return; if (b->release) b->release(b->ctx, b->ptr, b->len); delete b; }
void *nmb_buffer_contents(const NmbBuffer *b) { return b ? b->ptr : nullptr; }
uint64_t nmb_buffer_length(const NmbBuffer *b) { return b ? b->len : 0; }
uint64_t nmb_buffer_allocated_size(const NmbBuffer *b) { return b ? b->len : 0; }
NmbTexture *nmb_texture_new(NmbDevice *, const struct NmbTextureDescriptor *d) { auto *t = new NmbTexture(); if (d) t->desc = *d; return t; }
NmbTexture *nmb_texture_new_on_buffer(NmbBuffer *, const struct NmbTextureDescriptor *d, uint64_t, uint64_t, bool) {
    auto *t = new NmbTexture(); if (d) t->desc = *d; return t;
}
NmbTexture *nmb_texture_new_view(NmbTexture *base, uint64_t format, uint64_t kind, const uint64_t[2], const uint64_t[2], bool) {
    auto *t = new NmbTexture(); if (base) t->desc = base->desc; t->desc.format = format; if (kind) t->desc.type = kind; return t;
}
void nmb_texture_release(NmbTexture *t) { delete t; }
void nmb_texture_set_surface_seed(const NmbTexture *, uint32_t) {}
void nmb_texture_describe(const NmbTexture *t, struct NmbTextureDescriptor *out) { if (t && out) *out = t->desc; }
uint64_t nmb_texture_allocated_size(const NmbTexture *t) { return t ? t->size : 0; }
NmbQueue *nmb_queue_new(NmbDevice *) { return new NmbQueue{1}; }
NmbQueue *nmb_queue_new_with_max_command_buffer_count(NmbDevice *, size_t) { return new NmbQueue{1}; }
void nmb_queue_release(NmbQueue *q) { delete q; }
NmbCommandBuffer *nmb_command_buffer_new(NmbQueue *) { return new NmbCommandBuffer(); }
void nmb_command_buffer_release(NmbCommandBuffer *cb) { delete cb; }
bool nmb_command_buffer_keep(const NmbCommandBuffer *, const void *, uint32_t) { return true; }
bool nmb_command_buffer_on_scheduled(NmbCommandBuffer *cb, void (*h)(void *), void *ctx) { cb->on_sched = h; cb->on_sched_ctx = ctx; return true; }
bool nmb_command_buffer_on_completed(NmbCommandBuffer *cb, void (*h)(void *), void *ctx) { cb->on_comp = h; cb->on_comp_ctx = ctx; return true; }
bool nmb_command_buffer_commit(NmbCommandBuffer *cb) {
    cb->status = MTLCommandBufferStatusScheduled;
    if (cb->on_sched) cb->on_sched(cb->on_sched_ctx);
    if (cb->on_comp) {
        auto comp = cb->on_comp;
        void *ctx = cb->on_comp_ctx;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            cb->status = MTLCommandBufferStatusCompleted;
            comp(ctx);
        });
    } else {
        cb->status = MTLCommandBufferStatusCompleted;
    }
    return true;
}
uint64_t nmb_command_buffer_status(const NmbCommandBuffer *cb) { return cb ? cb->status.load() : MTLCommandBufferStatusError; }
size_t nmb_command_buffer_error(const NmbCommandBuffer *, char *out, size_t size) { if (out && size) strlcpy(out, gLastErr, size); return strlen(gLastErr); }
uint64_t nmb_command_buffer_metal_error_code(const NmbCommandBuffer *) { return 0; }
double nmb_command_buffer_gpu_time(const NmbCommandBuffer *, bool) { return 0.0; }
uint64_t nmb_command_buffer_diagnostic_id(const NmbCommandBuffer *) { return 1; }
bool nmb_command_buffer_cpu_prof(const NmbCommandBuffer *, uint64_t *out24) { if (out24) memset(out24, 0, 24 * sizeof(uint64_t)); return true; }

NmbEncoder *nmb_blit_encoder_new(NmbCommandBuffer *cb) { gBlitEncoders.fetch_add(1); return new NmbEncoder{cb, true}; }
NmbEncoder *nmb_render_encoder_new(NmbCommandBuffer *cb, const struct NmbRenderPassDescriptor *d) {
    if (d) {
        for (int i = 0; i < 8; ++i)
            if (d->colors[i].resolve_texture) gPassResolveTexNonNull.fetch_add(1);
    }
    return new NmbEncoder{cb, false};
}
bool nmb_encoder_end(NmbEncoder *e) { { std::lock_guard<std::mutex> l(gRecLock); gOrder.push_back("end"); } delete e; return true; }
void nmb_encoder_discard(NmbEncoder *e) { delete e; }
bool nmb_encoder_set_texture(NmbEncoder *, uint32_t, NmbTexture *, uint32_t) { gLegacySetCalls++; return true; }
bool nmb_blit_copy_texture(NmbEncoder *, NmbTexture *, uint64_t, uint64_t, const uint64_t[3],
                           const uint64_t[3], NmbTexture *, uint64_t, uint64_t, const uint64_t[3]) {
    gBlitCopies.fetch_add(1);
    return true;
}
bool nmb_render_set_depth_clip_mode(NmbEncoder *, uint64_t mode) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gDepthClipModes.push_back(mode);
    if (mode > 1) { gLastErr = "invalid depth clip mode"; return false; }
    return true;
}
bool nmb_render_set_color_store_action(NmbEncoder *, uint64_t action, uint32_t index) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gColorStoreActions.push_back({index, action});
    return true;
}
bool nmb_render_set_depth_store_action(NmbEncoder *, uint64_t action) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gDepthStoreActions.push_back(action);
    return true;
}
bool nmb_render_set_stencil_store_action(NmbEncoder *, uint64_t action) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gStencilStoreActions.push_back(action);
    return true;
}

NmbEvent *nmb_event_new(NmbDevice *, bool shared) { (void)shared; return new NmbEvent(); }
void nmb_event_release(NmbEvent *e) { delete e; }
uint64_t nmb_shared_event_value(const NmbEvent *e) { return e ? e->val.load() : 0; }
bool nmb_shared_event_set_value(NmbEvent *e, uint64_t v) { if (e) e->val.store(v); return true; }
bool nmb_shared_event_wait(NmbEvent *, uint64_t, uint64_t) { return true; }
bool nmb_shared_event_notify(NmbEvent *, uint64_t, void (*)(void *, uint64_t), void *) { return true; }

// Remaining unused stubs
const void *nmb_fixture_air(size_t *) { return nullptr; }
const void *nmb_scanout_convert_air(size_t *) { return nullptr; }
const void *nmb_function_constant_air(size_t *) { return nullptr; }
bool nmb_system_cache_open(const char *, const uint32_t *, size_t) { return true; }
void nmb_cache_readable_by_all(bool) {}
bool nmb_system_cache_counts(uint64_t[4]) { return true; }
uint8_t *nmb_system_cache_read(const char *, uint64_t, size_t *) { return nullptr; }
void nmb_system_cache_verdict(bool, uint64_t) {}
bool nmb_device_fast_path_counts(const NmbDevice *, uint64_t[15]) { return true; }
bool nmb_device_pass_counts(const NmbDevice *, uint64_t[10]) { return true; }
bool nmb_device_memory_counts(const NmbDevice *, uint64_t[10]) { return true; }
bool nmb_device_runtime_memory(const NmbDevice *, NmbRuntimeMemory *) { return true; }
bool nmb_device_memory_kinds(const NmbDevice *, uint64_t[48]) { return true; }
bool nmb_device_pipeline_counts(const NmbDevice *, uint64_t[8]) { return true; }
size_t nmb_stage_ring_read(uint64_t, void *, size_t, uint64_t *) { return 0; }
size_t nmb_device_release_kept_memory(const NmbDevice *) { return 0; }
bool nmb_no_copy_remaps(uint64_t[2]) { return true; }
size_t nmb_last_warning(char *, size_t) { return 0; }
bool nmb_device_max_threads_per_threadgroup(const NmbDevice *, uint64_t[3]) { return true; }
size_t nmb_device_vendor_name(const NmbDevice *, char *, size_t) { return 0; }
size_t nmb_device_family_waivers(const NmbDevice *, char *, size_t) { return 0; }
uint64_t nmb_device_linear_bytes_per_row(const NmbDevice *, uint64_t, uint64_t) { return 0; }
NmbBinaryArchive *nmb_binary_archive_new(NmbDevice *, const char *) { return nullptr; }
void nmb_binary_archive_release(NmbBinaryArchive *) {}
bool nmb_binary_archive_serialize(NmbBinaryArchive *, const char *) { return true; }
uint64_t nmb_buffer_gpu_address(const NmbBuffer *) { return 0; }
bool nmb_buffer_hold(const NmbBuffer *) { return true; }
void nmb_buffer_unhold(const NmbBuffer *) {}
NmbHeap *nmb_heap_new(NmbDevice *, uint64_t, uint64_t, uint64_t) { return nullptr; }
void nmb_heap_release(NmbHeap *) {}
uint64_t nmb_heap_size(const NmbHeap *) { return 0; }
uint64_t nmb_heap_used_size(const NmbHeap *) { return 0; }
uint64_t nmb_heap_allocated_size(const NmbHeap *) { return 0; }
uint64_t nmb_heap_max_available_size(const NmbHeap *, uint64_t) { return 0; }
uint64_t nmb_heap_set_purgeable_state(const NmbHeap *, uint64_t) { return 0; }
NmbBuffer *nmb_heap_new_buffer(const NmbHeap *, uint64_t, uint64_t, uint64_t) { return nullptr; }
NmbTexture *nmb_heap_new_texture(const NmbHeap *, const struct NmbTextureDescriptor *, uint64_t) { return nullptr; }
bool nmb_device_heap_texture_size_and_align(const NmbDevice *, const struct NmbTextureDescriptor *, uint64_t[2]) { return true; }
bool nmb_device_heap_buffer_size_and_align(const NmbDevice *, uint64_t, uint64_t, uint64_t[2]) { return true; }
NmbTexture *nmb_texture_new_on_surface(NmbDevice *, NmbBuffer *, const struct NmbTextureDescriptor *, uint64_t, uint64_t, uint32_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint32_t, NmbSurfaceSeedFn, const void *) { return nullptr; }
bool nmb_ycbcr_surface_counts(const NmbDevice *, uint64_t[14]) { return true; }
NmbTexture *nmb_texture_new_linear(NmbBuffer *, const struct NmbTextureDescriptor *, uint64_t, uint64_t, uint64_t) { return nullptr; }
uint64_t nmb_texture_set_purgeable_state(const NmbTexture *, uint64_t) { return 0; }
uint64_t nmb_buffer_set_purgeable_state(const NmbBuffer *, uint64_t) { return 0; }
bool nmb_texture_hold(const NmbTexture *) { return true; }
void nmb_texture_unhold(const NmbTexture *) {}
uint64_t nmb_device_current_allocated_size(const NmbDevice *) { return 0; }
bool nmb_texture_make_aliasable(const NmbTexture *) { return true; }
bool nmb_texture_is_aliasable(const NmbTexture *) { return true; }
bool nmb_buffer_make_aliasable(const NmbBuffer *) { return true; }
bool nmb_buffer_is_aliasable(const NmbBuffer *) { return true; }
NmbTexture *nmb_texture_new_view_swizzle(NmbTexture *, uint64_t, uint64_t, const uint64_t[2], const uint64_t[2], uint64_t) { return nullptr; }
uint32_t nmb_function_constant_count(const NmbFunction *) { return 0; }
size_t nmb_function_constant_name_size(const NmbFunction *, uint32_t) { return 0; }
bool nmb_function_constant_at(const NmbFunction *, uint32_t, char *, size_t, uint64_t *, uint64_t *, bool *) { return true; }
int32_t nmb_function_attribute_count(const NmbFunction *) { return 0; }
size_t nmb_function_attribute_at(const NmbFunction *, uint32_t, char *, size_t, uint64_t[5]) { return 0; }
bool nmb_render_set_viewports(NmbEncoder *, const double *, size_t) { return true; }
bool nmb_render_set_scissors(NmbEncoder *, const uint64_t *, size_t) { return true; }
bool nmb_texture_replace(NmbTexture *, const uint64_t[6], uint64_t, uint64_t, const void *, uint64_t, uint64_t, uint64_t) {
    gReplaceCalls.fetch_add(1);
    if (gLastSeedFn && gLastSeedCtx) gSeedDuringReplace.store(gLastSeedFn(gLastSeedCtx));
    return true;
}
bool nmb_texture_get_bytes(const NmbTexture *, void *, uint64_t, uint64_t, uint64_t, const uint64_t[6], uint64_t, uint64_t) { return true; }
NmbLibrary *nmb_library_new(NmbDevice *, const void *, size_t, bool) { return nullptr; }
void nmb_library_release(NmbLibrary *) {}
uint32_t nmb_library_function_count(const NmbLibrary *) { return 0; }
size_t nmb_library_function_name(const NmbLibrary *, uint32_t, char *, size_t) { return 0; }
NmbFunction *nmb_function_new(NmbLibrary *, const char *) { return nullptr; }
NmbFunction *nmb_function_new_specialized(NmbLibrary *, const char *, const struct NmbConstant *, uint32_t) { return nullptr; }
NmbFunction *nmb_function_new_zero_constants(NmbLibrary *, const char *) { return nullptr; }
NmbFunction *nmb_function_new_required_constants(NmbLibrary *, const char *, uint32_t) { return nullptr; }
NmbFunction *nmb_function_new_specialized_zero_rest(NmbLibrary *, const char *, const struct NmbConstant *, uint32_t) { return nullptr; }
void nmb_function_release(NmbFunction *) {}
uint64_t nmb_function_type(const NmbFunction *) { return 0; }
uint64_t nmb_function_patch_type(const NmbFunction *) { return 0; }
int64_t nmb_function_patch_control_point_count(const NmbFunction *) { return 0; }
bool nmb_function_set_specialized_name(NmbFunction *, const char *) { return true; }
NmbComputePipeline *nmb_compute_pipeline_new(NmbDevice *, NmbFunction *) { return nullptr; }
NmbComputePipeline *nmb_compute_pipeline_new_with_descriptor(NmbDevice *, const struct NmbComputePipelineDescriptor *, const struct NmbPipelineOptions *) { return nullptr; }
void nmb_compute_pipeline_release(NmbComputePipeline *) {}
uint64_t nmb_compute_pipeline_max_threads(const NmbComputePipeline *) { return 0; }
uint64_t nmb_compute_pipeline_execution_width(const NmbComputePipeline *) { return 0; }
NmbRenderPipeline *nmb_render_pipeline_new(NmbDevice *, const struct NmbRenderPipelineDescriptor *) { return nullptr; }
NmbComputePipeline *nmb_compute_pipeline_new_with_options(NmbDevice *, NmbFunction *, const struct NmbPipelineOptions *) { return nullptr; }
NmbRenderPipeline *nmb_render_pipeline_new_with_options(NmbDevice *, const struct NmbRenderPipelineDescriptor *, const struct NmbPipelineOptions *) { return nullptr; }
bool nmb_binary_archive_add_render(NmbBinaryArchive *, const struct NmbRenderPipelineDescriptor *) { return true; }
bool nmb_binary_archive_add_compute(NmbBinaryArchive *, NmbFunction *) { return true; }
bool nmb_binary_archive_add_compute_descriptor(NmbBinaryArchive *, const struct NmbComputePipelineDescriptor *) { return true; }
void nmb_render_pipeline_release(NmbRenderPipeline *) {}
NmbReflection *nmb_render_pipeline_reflection(const struct NmbRenderPipelineDescriptor *) { return nullptr; }
NmbReflection *nmb_compute_pipeline_reflection(const struct NmbComputePipelineDescriptor *) { return nullptr; }
const char *nmb_reflection_json(const NmbReflection *) { return nullptr; }
void nmb_reflection_release(NmbReflection *) {}
NmbSampler *nmb_sampler_new(NmbDevice *, const struct NmbSamplerDescriptor *) { return reinterpret_cast<NmbSampler *>(new int(1)); }
void nmb_sampler_release(NmbSampler *s) { delete reinterpret_cast<int *>(s); }
NmbDepthStencil *nmb_depth_stencil_new(NmbDevice *, const struct NmbDepthStencilDescriptor *) { return reinterpret_cast<NmbDepthStencil *>(new int(2)); }
void nmb_depth_stencil_release(NmbDepthStencil *d) { delete reinterpret_cast<int *>(d); }
int nmb_command_buffer_uses_buffer(const NmbCommandBuffer *, const NmbBuffer *) { return 0; }
int nmb_command_buffer_uses_texture(const NmbCommandBuffer *, const NmbTexture *) { return 0; }
bool nmb_command_buffer_signal_event(NmbCommandBuffer *, NmbEvent *, uint64_t) { return true; }
bool nmb_command_buffer_wait_event(NmbCommandBuffer *, NmbEvent *, uint64_t) { return true; }
NmbFence *nmb_fence_new(NmbDevice *) { return reinterpret_cast<NmbFence *>(new int(3)); }
void nmb_fence_release(NmbFence *f) { delete reinterpret_cast<int *>(f); }
bool nmb_encoder_update_fence(NmbEncoder *, NmbFence *, uint64_t) { std::lock_guard<std::mutex> l(gRecLock); gOrder.push_back("updateFence"); return true; }
bool nmb_encoder_wait_fence(NmbEncoder *, NmbFence *, uint64_t) { return true; }
NmbEncoder *nmb_compute_encoder_new(NmbCommandBuffer *) { return nullptr; }
NmbEncoder *nmb_compute_encoder_with_dispatch(NmbCommandBuffer *, uint64_t) { return nullptr; }
bool nmb_encoder_use_resource(NmbEncoder *, const NmbBuffer *, const NmbTexture *, uint64_t, uint64_t) { return true; }
bool nmb_encoder_use_heap(NmbEncoder *, const NmbCommandBuffer *, const NmbHeap *, uint64_t) { return true; }
bool nmb_heap_hold(const NmbHeap *) { return true; }
void nmb_heap_unhold(const NmbHeap *) {}
bool nmb_encoder_memory_barrier(NmbEncoder *, uint64_t, uint64_t) { std::lock_guard<std::mutex> l(gRecLock); gOrder.push_back("barrier"); return true; }
bool nmb_encoder_set_buffer(NmbEncoder *, uint32_t, NmbBuffer *, uint64_t, uint32_t) { gLegacySetCalls++; return true; }
bool nmb_encoder_set_buffer_offset(NmbEncoder *, uint32_t, uint64_t, uint32_t) { return true; }
bool nmb_encoder_set_bytes(NmbEncoder *, uint32_t, const void *, size_t, uint32_t) { gLegacySetCalls++; return true; }
bool nmb_encoder_set_sampler(NmbEncoder *, uint32_t, NmbSampler *, uint32_t) { gLegacySetCalls++; return true; }
NmbRenderPipeline *nmb_tile_pipeline_new(NmbDevice *, const NmbTilePipelineDescriptor *, const struct NmbPipelineOptions *) { return nullptr; }
bool nmb_render_tile_size(NmbEncoder *, uint64_t *) { return true; }
bool nmb_render_dispatch_threads_per_tile(NmbEncoder *, const uint64_t *) { return true; }
bool nmb_render_dispatch_threads_per_tile_in_region(NmbEncoder *, const uint64_t *, const uint64_t *) { return true; }
bool nmb_render_set_threadgroup_memory_length(NmbEncoder *, uint64_t, uint64_t, uint32_t) { return true; }
bool nmb_compute_set_pipeline(NmbEncoder *, NmbComputePipeline *) { return true; }
bool nmb_compute_set_threadgroup_memory(NmbEncoder *, uint32_t, uint32_t) { return true; }
bool nmb_compute_dispatch(NmbEncoder *, const uint64_t[3], const uint64_t[3], bool) { return true; }
bool nmb_compute_dispatch_indirect(NmbEncoder *, NmbBuffer *, uint64_t, const uint64_t[3]) { return true; }
bool nmb_render_set_pipeline(NmbEncoder *, NmbRenderPipeline *) { return true; }
bool nmb_render_set_depth_stencil(NmbEncoder *, NmbDepthStencil *) { return true; }
bool nmb_render_set_viewport(NmbEncoder *, const double[6]) { return true; }
bool nmb_render_set_scissor(NmbEncoder *, const uint64_t[4]) { return true; }
bool nmb_render_set_raster(NmbEncoder *, uint64_t, uint64_t, uint64_t) { return true; }
bool nmb_render_set_stencil_reference(NmbEncoder *, uint32_t, uint32_t) { return true; }
bool nmb_render_set_blend_color(NmbEncoder *, const float[4]) { return true; }
bool nmb_render_set_depth_bias(NmbEncoder *, float, float, float) { return true; }
bool nmb_render_set_line_width(NmbEncoder *, float) { return true; }
bool nmb_render_set_visibility_mode(NmbEncoder *, uint64_t, uint64_t) { return true; }
bool nmb_render_draw(NmbEncoder *, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t) { gLegacySetCalls++; return true; }
bool nmb_render_draw_indexed(NmbEncoder *, uint64_t, uint32_t, uint64_t, NmbBuffer *, uint64_t, uint32_t, int32_t, uint32_t) { gLegacySetCalls++; return true; }
bool nmb_render_set_tessellation_factor_buffer(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t) { return true; }
bool nmb_render_set_tessellation_factor_scale(NmbEncoder *, float) { return true; }
bool nmb_render_draw_patches(NmbEncoder *, uint32_t, uint32_t, uint32_t, NmbBuffer *, uint64_t, NmbBuffer *, uint64_t, uint32_t, uint32_t, NmbBuffer *, uint64_t) { return true; }
bool nmb_blit_copy_buffer(NmbEncoder *, NmbBuffer *, uint64_t, NmbBuffer *, uint64_t, uint64_t) { return true; }
bool nmb_blit_fill_buffer(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t, uint8_t) { return true; }
bool nmb_blit_buffer_to_texture(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t, uint64_t, const uint64_t[3], NmbTexture *, uint64_t, uint64_t, const uint64_t[3]) { return true; }
bool nmb_blit_texture_to_buffer(NmbEncoder *, NmbTexture *, uint64_t, uint64_t, const uint64_t[3], const uint64_t[3], NmbBuffer *, uint64_t, uint64_t, uint64_t) { return true; }
bool nmb_render_draw_indirect(NmbEncoder *, uint64_t, NmbBuffer *, uint64_t) { return true; }
bool nmb_render_draw_indexed_indirect(NmbEncoder *, uint64_t, uint64_t, NmbBuffer *, uint64_t, NmbBuffer *, uint64_t) { return true; }
bool nmb_blit_buffer_to_texture_options(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t, uint64_t, const uint64_t[3], NmbTexture *, uint64_t, uint64_t, const uint64_t[3], uint64_t) { return true; }
bool nmb_blit_texture_to_buffer_options(NmbEncoder *, NmbTexture *, uint64_t, uint64_t, const uint64_t[3], const uint64_t[3], NmbBuffer *, uint64_t, uint64_t, uint64_t, uint64_t) { return true; }
bool nmb_blit_generate_mipmaps(NmbEncoder *, NmbTexture *) { return true; }
} // extern "C"

@interface NSObject (NBWave1PrivateQueries)
- (BOOL)supportsTexture2DMultisampleArray;
- (void)setProtectionOptions:(uint64_t)options;
@end

#define CHECK(cond, msg) do { if (!(cond)) { std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg); return 1; } } while (0)

[[maybe_unused]] static id<MTLTexture> makeTex(id<MTLDevice> dev, NSUInteger samples) {
    auto *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.sampleCount = samples;
    if (samples > 1) d.textureType = MTLTextureType2DMultisample;
    return [dev newTextureWithDescriptor:d];
}
int main() {
    @autoreleasepool {
        setenv("METAL2VULKAN_CMD_BATCH", "1", 1);
        setenv("METAL2VULKAN_SINGLE_CONSUMER", "1", 1);

        id<MTLDevice> dev = native_bridge_metal_open("mock", "/tmp", 0x4d3438, onMissing);
        assert(dev != nil);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        assert(q != nil);

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> rt = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> vb = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ib = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];
        MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
        id<MTLDepthStencilState> ds = [dev newDepthStencilStateWithDescriptor:dsd];
        id<MTLFence> fence = [dev newFence];

        NSDictionary *surfProps = @{
            (id)kIOSurfaceWidth: @64,
            (id)kIOSurfaceHeight: @64,
            (id)kIOSurfaceBytesPerElement: @4,
            (id)kIOSurfacePixelFormat: @(0x42475241),
        };
        IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)surfProps);
        assert(surf != nullptr);
        id<MTLTexture> surfTex = [dev newTextureWithDescriptor:td iosurface:surf plane:0];
        assert(surfTex != nil);

        // Test 1-4: POD batching, setBytes copy independence, sound dedup, IOSurface seed invalidation, flush boundaries
        {
            { std::lock_guard<std::mutex> l(gRecLock); gBatches.clear(); } { std::lock_guard<std::mutex> l(gRecLock); gOrder.clear(); } gLegacySetCalls = 0;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = rt;
            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];

            [enc setDepthStencilState:ds];
            [enc setDepthStencilState:ds]; // deduped
            [enc setVertexBuffer:vb offset:16 atIndex:0];
            [enc setVertexBuffer:vb offset:16 atIndex:0]; // deduped
            [enc setVertexBufferOffset:16 atIndex:0];     // deduped (active buffer)
            [enc setVertexBufferOffset:32 atIndex:0];     // emitted (offset changed)
            [enc setVertexBufferOffset:0 atIndex:5];      // NOT deduped (unbound slot -> NoBufferAtIndex)

            uint32_t payload[4] = {0x11223344, 0x55667788, 0x99AABBCC, 0xDDEEFF00};
            [enc setFragmentBytes:payload length:sizeof(payload) atIndex:1];
            // Mutate caller memory immediately — POD batch must preserve snapshot!
            memset(payload, 0xAA, sizeof(payload));
            [enc setFragmentBufferOffset:8 atIndex:1];    // NOT deduped (setBytes slot -> NoBufferAtIndex)

            [enc setFragmentTexture:surfTex atIndex:0];
            [enc setFragmentTexture:surfTex atIndex:0];   // deduped (seed unchanged)
            // Bump IOSurface seed -> must NOT be deduped and must carry NMB_BATCH_FLAG_SURFACE_SEED
            IOSurfaceLock(surf, 0, nullptr);
            IOSurfaceUnlock(surf, 0, nullptr);
            [enc setFragmentTexture:surfTex atIndex:0];   // emitted with new seed

            [enc setFragmentSamplerState:samp atIndex:0];
            [enc setFragmentSamplerState:samp atIndex:0]; // deduped

            MTLViewport vp = {0, 0, 64, 64, 0, 1};
            [enc setViewport:vp];
            MTLScissorRect sc = {0, 0, 64, 64};
            [enc setScissorRect:sc];
            [enc setCullMode:MTLCullModeBack];
            [enc setStencilReferenceValue:0x42];
            [enc setStencilReferenceValue:0x42];          // deduped
            [enc setBlendColorRed:1.0f green:0.5f blue:0.25f alpha:1.0f];
            [enc setBlendColorRed:1.0f green:0.5f blue:0.25f alpha:1.0f]; // deduped
            [enc setDepthBias:1.0f slopeScale:2.0f clamp:0.5f];
            [enc setDepthBias:1.0f slopeScale:2.0f clamp:0.5f]; // deduped
            [enc setDepthClipMode:MTLDepthClipModeClamp];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

            // Flush boundary 1: barrier resets cache
            [enc memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
            // Same buffer/texture/sampler after barrier must be re-emitted (cache reset)
            [enc setVertexBuffer:vb offset:32 atIndex:0];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0];

            // Flush boundary 2: updateFence
            [enc updateFence:fence afterStages:MTLRenderStageFragment];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];

            assert(gLegacySetCalls.load() == 0);
            assert(gBatches.size() == 2);
            assert(gOrder.size() == 5);
            assert(gOrder[0].rfind("batch:", 0) == 0);
            assert(gOrder[1] == "barrier");
            assert(gOrder[2] == "batch:2");
            assert(gOrder[3] == "updateFence");
            assert(gOrder[4] == "end");

            // Verify batch 0 contents & setBytes immutability + surface seed flag
            const auto &b0 = gBatches[0];
            assert(b0.version == NMB_BATCH_VERSION);
            bool sawBytes = false;
            int texCount = 0;
            bool sawSecondTexSeed = false;
            int bufOffCount = 0;
            for (const auto &c : b0.cmds) {
                if (c.op == NMB_BATCH_OP_SET_BYTES) {
                    sawBytes = true;
                    assert(c.c == sizeof(payload));
                    uint32_t got[4] = {};
                    memcpy(got, b0.arena.data() + c.a, sizeof(got));
                    assert(got[0] == 0x11223344 && got[3] == 0xDDEEFF00);
                } else if (c.op == NMB_BATCH_OP_SET_TEXTURE) {
                    texCount++;
                    if (texCount == 2) sawSecondTexSeed = (c.flags & NMB_BATCH_FLAG_SURFACE_SEED) != 0;
                } else if (c.op == NMB_BATCH_OP_SET_BUFFER_OFFSET) {
                    bufOffCount++;
                }
            }
            assert(sawBytes);
            assert(texCount == 2);
            assert(sawSecondTexSeed);
            // Expected buffer offsets: offset=32 on slot 0, offset=0 on unbound slot 5, offset=8 on setBytes slot 1
            assert(bufOffCount == 3);
        }

        // Test 5: Error propagation + unreleased encoder discard cleanup (no leak under ASan)
        {
            { std::lock_guard<std::mutex> l(gRecLock); gBatches.clear(); } { std::lock_guard<std::mutex> l(gRecLock); gOrder.clear(); }
            gFailNextBatch.store(1);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = rt;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
            [enc setVertexBuffer:vb offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            assert(cb.status == MTLCommandBufferStatusError);
        }
        {
            // Dropped encoder without endEncoding must not leak _podState
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = rt;
            @autoreleasepool {
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                [enc setVertexBuffer:vb offset:0 atIndex:0];
                (void)enc;
            }
        }

        // Test 6: Single-consumer inline commit does NOT deadlock on caller-held lock in addScheduledHandler:
        {
            gTriggerInlineSchedule.store(true);
            std::mutex callerLock;
            std::atomic<bool> schedRan{false};
            std::mutex *callerLockPtr = &callerLock;
            std::atomic<bool> *schedRanPtr = &schedRan;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [cb addScheduledHandler:^(id<MTLCommandBuffer>) {
                std::lock_guard<std::mutex> g(*callerLockPtr);
                schedRanPtr->store(true);
            }];
            {
                std::lock_guard<std::mutex> g(callerLock);
                // Must NOT deadlock even though nmb_command_buffer_commit invokes on_sched synchronously!
                [cb commit];
            }
            [cb waitUntilScheduled];
            assert(schedRan.load());
            [cb waitUntilCompleted];
        }

        // Both GPU completions may arrive while the scheduled callbacks are held. Waiting
        // inside either callback must not depend on that callback returning.
        {
            auto release=dispatch_semaphore_create(0), entered=dispatch_semaphore_create(0);
            auto done=dispatch_semaphore_create(0);
            id<MTLCommandBuffer> first=[q commandBuffer], second=[q commandBuffer];
            for(id<MTLCommandBuffer> cb in @[first,second]) {
                id<MTLCommandBuffer> peer=cb==first?second:first;
                __block bool scheduled=false;
                [cb addScheduledHandler:^(id<MTLCommandBuffer> current) {
                    dispatch_semaphore_signal(entered);
                    assert(!dispatch_semaphore_wait(release,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC)));
                    assert(current.status==MTLCommandBufferStatusScheduled);
                    [peer waitUntilScheduled];[peer waitUntilCompleted];
                    [current waitUntilScheduled];[current waitUntilCompleted];
                    scheduled=true;
                }];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> current) {
                    assert(scheduled);
                    [current waitUntilCompleted];
                    dispatch_semaphore_signal(done);
                }];
            }
            [first commit];[second commit];
            for(int i=0;i<2;++i)assert(!dispatch_semaphore_wait(entered,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC)));
            for(int i=0;i<2;++i)dispatch_semaphore_signal(release);
            for(int i=0;i<2;++i)assert(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC)));
            [first waitUntilCompleted];[second waitUntilCompleted];
        }
        {
            id<MTLCommandBuffer> cb=[q commandBuffer];
            [cb setLabel:@"local refusal"];
            auto blit=[cb blitCommandEncoder];
            [blit endEncoding];
            [(id)cb setProtectionOptions:1];
            __block bool scheduled=false;
            [cb addScheduledHandler:^(id<MTLCommandBuffer> current) {
                [current waitUntilScheduled];[current waitUntilCompleted];
                assert(current.status==MTLCommandBufferStatusError && current.error);
                scheduled=true;
            }];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> current) {
                assert(scheduled && current.error);
            }];
            [cb commit];[cb waitUntilCompleted];
            assert(scheduled);
        }
        CFRelease(surf);
        std::printf("PASS: render_batch_host (N1 POD batching, dedup, setBytes, flush, single-consumer)\n");
    }
    return 0;
}
