// SPDX-License-Identifier: MIT
// Host qualification for AdrenoMetal game-readiness capabilities:
//   1. Async pipeline creation (METAL2VULKAN_ASYNC_PSO=1): off-caller-thread delivery,
//      descriptor snapshotting, exact-once callbacks, identical NSError, and sync default.
//   2. Explicit capability queries: supportsBCTextureCompression and strict single-sample
//      consistency under METAL2VULKAN_CAPS_STRICT=1.
//   3. Device newArgumentEncoderWithArguments:: layout, encoding, array elements, and
//      refusal of empty/invalid/unsupported descriptor types.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <vector>
#include "../NativeBridgeMetalFrontend.h"
#include "NativeMetalObjects.h"

@interface NSObject (GameCapsHostChecks)
- (BOOL)supportsTexture2DMultisampleArray;
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
                            completionHandler:(void (^)(id<MTLComputePipelineState>, NSError *))handler;
@end

#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL %d: ", __LINE__);                       \
            std::fprintf(stderr, __VA_ARGS__);                                 \
            std::fprintf(stderr, "\n");                                        \
            return 1;                                                          \
        }                                                                      \
    } while (0)

static MTLArgumentDescriptor *makeArg(MTLDataType type, NSUInteger index, NSUInteger arrayLen = 0,
                                      NSUInteger blockAlign = 0) {
    MTLArgumentDescriptor *d = [MTLArgumentDescriptor argumentDescriptor];
    d.dataType = type;
    d.index = index;
    d.arrayLength = arrayLen;
    d.access = MTLBindingAccessReadOnly;
    d.textureType = MTLTextureType2D;
    d.constantBlockAlignment = blockAlign;
    return d;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) {
            std::fprintf(stderr, "usage: %s <vulkan-loader> <cache-dir>\n", argv[0]);
            return 2;
        }
        unsetenv("NATIVE_METAL_SINGLE_SAMPLE");
        unsetenv("METAL2VULKAN_HONEST_SAMPLES");
        unsetenv("METAL2VULKAN_CAPS_STRICT");
        unsetenv("METAL2VULKAN_ASYNC_PSO");

        id<MTLDevice> device = native_bridge_metal_open(argv[1], argv[2], 0x67636170, nullptr);
        CHECK(device != nil, "native_bridge_metal_open failed");

        // --- 1. Capabilities: supportsBCTextureCompression & METAL2VULKAN_CAPS_STRICT ---
        CHECK([device respondsToSelector:@selector(supportsBCTextureCompression)],
              "device lacks supportsBCTextureCompression");
        const BOOL bc = device.supportsBCTextureCompression;
        CHECK(bc == YES || bc == NO, "supportsBCTextureCompression not boolean");

        CHECK([device respondsToSelector:@selector(supportsTextureSampleCount:)],
              "device lacks supportsTextureSampleCount:");
        CHECK([device supportsTextureSampleCount:1] == YES, "1x sample count must be supported");

        setenv("METAL2VULKAN_CAPS_STRICT", "1", 1);
        CHECK([device supportsTextureSampleCount:1] == YES, "strict 1x sample count");
        CHECK([device supportsTextureSampleCount:2] == NO, "strict 2x sample count must be NO");
        CHECK([device supportsTextureSampleCount:4] == NO, "strict 4x sample count must be NO");
        CHECK([device supportsTextureSampleCount:8] == NO, "strict 8x sample count must be NO");
        CHECK([device supportsTextureSampleCount:0] == NO, "strict 0x sample count must be NO");
        if ([(id)device respondsToSelector:@selector(supportsTexture2DMultisampleArray)]) {
            CHECK([(id)device supportsTexture2DMultisampleArray] == NO,
                  "strict supportsTexture2DMultisampleArray must be NO");
        }
        unsetenv("METAL2VULKAN_CAPS_STRICT");

        // --- 2. newArgumentEncoderWithArguments: ---
        CHECK([device respondsToSelector:@selector(newArgumentEncoderWithArguments:)],
              "device lacks newArgumentEncoderWithArguments:");

        NSArray<MTLArgumentDescriptor *> *validArgs = @[
            makeArg(MTLDataTypePointer, 0),
            makeArg(MTLDataTypeTexture, 1, 3),
            makeArg(MTLDataTypeSampler, 5),
            makeArg(MTLDataTypeFloat4, 10, 0, 32),
            makeArg(MTLDataTypeUInt, 11),
        ];
        id<MTLArgumentEncoder> enc = [device newArgumentEncoderWithArguments:validArgs];
        CHECK(enc != nil, "valid newArgumentEncoderWithArguments: returned nil");
        CHECK([(id)enc conformsToProtocol:@protocol(MTLArgumentEncoder)],
              "encoder does not conform to MTLArgumentEncoder");
        CHECK(enc.encodedLength == 96, "expected encodedLength 96, got %lu",
              (unsigned long)enc.encodedLength);
        CHECK(enc.alignment == 16, "expected alignment 16, got %lu",
              (unsigned long)enc.alignment);

        id<MTLBuffer> argBuf = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> targetBuf = [device newBufferWithLength:64 options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:4
                                                                                     height:4
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [device newTextureWithDescriptor:td];
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        CHECK(argBuf && targetBuf && tex && sampler, "failed to create test resources");

        std::memset(argBuf.contents, 0, 256);
        [enc setArgumentBuffer:argBuf offset:0];
        [enc setBuffer:targetBuf offset:0 atIndex:0];
        [enc setTexture:tex atIndex:1];
        [enc setTexture:tex atIndex:3];
        [enc setSamplerState:sampler atIndex:5];
        float *c0 = (float *)[enc constantDataAtIndex:10];
        uint32_t *c1 = (uint32_t *)[enc constantDataAtIndex:11];
        CHECK(c0 != nullptr && c1 != nullptr, "constantDataAtIndex returned null");
        c0[0] = 1.5f;
        c0[1] = -2.25f;
        c0[2] = 3.0f;
        c0[3] = 4.5f;
        *c1 = 0x12345678u;

        const uint8_t *raw = (const uint8_t *)argBuf.contents;
        uint64_t encodedBufAddr = 0;
        std::memcpy(&encodedBufAddr, raw + 0, sizeof(encodedBufAddr));
        CHECK(encodedBufAddr == targetBuf.gpuAddress, "encoded buffer address mismatch");
        float readFloat = 0.0f;
        uint32_t readUInt = 0;
        std::memcpy(&readFloat, raw + 64, sizeof(readFloat));
        std::memcpy(&readUInt, raw + 80, sizeof(readUInt));
        CHECK(readFloat == 1.5f && readUInt == 0x12345678u, "encoded constant mismatch");

        // Array element 1 starts at encodedLength (96).
        [enc setArgumentBuffer:argBuf startOffset:0 arrayElement:1];
        uint32_t *elem1Const = (uint32_t *)[enc constantDataAtIndex:11];
        CHECK(elem1Const != nullptr, "element 1 constantDataAtIndex returned null");
        *elem1Const = 0xCAFEBABEu;
        uint32_t readElem1 = 0;
        std::memcpy(&readElem1, raw + 96 + 80, sizeof(readElem1));
        CHECK(readElem1 == 0xCAFEBABEu, "arrayElement 1 constant offset mismatch");

        // Refusal cases: empty, non-descriptor, unsupported data types, invalid constantBlockAlignment.
        CHECK([device newArgumentEncoderWithArguments:@[]] == nil, "empty array must return nil");
        CHECK([device newArgumentEncoderWithArguments:(NSArray *)@[@"bad"]] == nil,
              "non-descriptor element must return nil");
        const MTLDataType badTypes[] = {
            MTLDataTypeNone,
            MTLDataTypeStruct,
            MTLDataTypeArray,
            MTLDataTypeRenderPipeline,
            MTLDataTypeComputePipeline,
            MTLDataTypeIndirectCommandBuffer,
        };
        for (MTLDataType bad : badTypes) {
            CHECK([device newArgumentEncoderWithArguments:@[makeArg(bad, 0)]] == nil,
                  "unsupported dataType %lu must return nil", (unsigned long)bad);
        }
        NSArray<MTLArgumentDescriptor *> *badAlignArgs = @[
            makeArg(MTLDataTypeFloat, 0),
            makeArg(MTLDataTypeFloat, 1, 0, 16),
        ];
        CHECK([device newArgumentEncoderWithArguments:badAlignArgs] == nil,
              "non-first constantBlockAlignment must return nil");

        // --- 3. Async PSO creation (METAL2VULKAN_ASYNC_PSO=0 vs 1) ---
        size_t airBytes = 0;
        const void *air = nmb_fixture_air(&airBytes);
        id<MTLLibrary> lib = native_bridge_metal_library_with_air(air, airBytes);
        CHECK(lib != nil, "fixture library failed");
        id<MTLFunction> vert = [lib newFunctionWithName:@"colored_vertex"];
        id<MTLFunction> frag = [lib newFunctionWithName:@"colored_fragment"];
        id<MTLFunction> kern = [lib newFunctionWithName:@"scale_and_offset"];
        CHECK(vert && frag && kern, "fixture functions missing");

        const pthread_t caller = pthread_self();

        // Sync default (METAL2VULKAN_ASYNC_PSO unset): handler executes on caller thread before return.
        {
            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = vert;
            rpd.fragmentFunction = frag;
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            __block int calls = 0;
            __block BOOL onCaller = NO;
            __block id<MTLRenderPipelineState> built = nil;
            __block NSError *builtErr = nil;
            [device newRenderPipelineStateWithDescriptor:rpd
                                       completionHandler:^(id<MTLRenderPipelineState> state, NSError *err) {
                                           calls++;
                                           onCaller = pthread_equal(pthread_self(), caller) != 0;
                                           built = state;
                                           builtErr = err;
                                       }];
            CHECK(calls == 1 && onCaller && built != nil && builtErr == nil,
                  "sync render completion handler failed (calls=%d onCaller=%d)", calls, onCaller);
        }

        // Sync vs Async error parity (missing vertex function).
        NSError *syncErr = nil;
        {
            MTLRenderPipelineDescriptor *bad = [MTLRenderPipelineDescriptor new];
            bad.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            CHECK([device newRenderPipelineStateWithDescriptor:bad error:&syncErr] == nil && syncErr != nil,
                  "expected sync error for empty render descriptor");
        }

        setenv("METAL2VULKAN_ASYNC_PSO", "1", 1);

        // Async render with immediate descriptor mutation to verify input snapshotting.
        {
            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = vert;
            rpd.fragmentFunction = frag;
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            std::atomic<int> calls{0};
            std::atomic<int> *callsPtr = &calls;
            __block BOOL offCaller = NO;
            __block id<MTLRenderPipelineState> built = nil;
            __block NSError *builtErr = nil;
            [device newRenderPipelineStateWithDescriptor:rpd
                                       completionHandler:^(id<MTLRenderPipelineState> state, NSError *err) {
                                           callsPtr->fetch_add(1);
                                           offCaller = pthread_equal(pthread_self(), caller) == 0;
                                           built = state;
                                           builtErr = err;
                                           dispatch_semaphore_signal(done);
                                       }];
            // Mutate descriptor immediately on caller thread; snapshot must keep valid functions.
            rpd.vertexFunction = nil;
            rpd.fragmentFunction = nil;
            CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0,
                  "async render timed out");
            CHECK(calls.load() == 1 && offCaller && built != nil && builtErr == nil,
                  "async render failed (calls=%d offCaller=%d err=%s)", calls.load(), offCaller,
                  builtErr.localizedDescription.UTF8String ?: "none");
        }

        // Async render error parity (exact same NSError domain/code/description as sync).
        {
            MTLRenderPipelineDescriptor *bad = [MTLRenderPipelineDescriptor new];
            bad.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block int calls = 0;
            __block BOOL offCaller = NO;
            __block id<MTLRenderPipelineState> built = nil;
            __block NSError *asyncErr = nil;
            [device newRenderPipelineStateWithDescriptor:bad
                                                 options:MTLPipelineOptionNone
                                       completionHandler:^(id<MTLRenderPipelineState> state,
                                                           MTLRenderPipelineReflection *reflection, NSError *err) {
                                           (void)reflection;
                                           calls++;
                                           offCaller = pthread_equal(pthread_self(), caller) == 0;
                                           built = state;
                                           asyncErr = err;
                                           dispatch_semaphore_signal(done);
                                       }];
            CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0,
                  "async error render timed out");
            CHECK(calls == 1 && offCaller && built == nil && asyncErr != nil, "async error render unexpected");
            CHECK([asyncErr.domain isEqualToString:syncErr.domain] && asyncErr.code == syncErr.code &&
                      [asyncErr.localizedDescription isEqualToString:syncErr.localizedDescription],
                  "async NSError differed from sync NSError");
        }

        // Async compute descriptor + function + options+reflection variants + burst concurrency.
        {
            const int burst = 6;
            dispatch_group_t group = dispatch_group_create();
            std::atomic<int> completed{0};
            std::atomic<int> offThread{0};
            std::atomic<int> *completedPtr = &completed;
            std::atomic<int> *offThreadPtr = &offThread;
            for (int i = 0; i < burst; ++i) {
                dispatch_group_enter(group);
                if (i % 2 == 0) {
                    MTLComputePipelineDescriptor *cpd = [MTLComputePipelineDescriptor new];
                    cpd.computeFunction = kern;
                    [device newComputePipelineStateWithDescriptor:cpd
                                                          options:MTLPipelineOptionBindingInfo
                                                completionHandler:^(id<MTLComputePipelineState> state,
                                                                    MTLComputePipelineReflection *refl, NSError *err) {
                                                    (void)refl;
                                                    if (state && !err) completedPtr->fetch_add(1);
                                                    if (!pthread_equal(pthread_self(), caller)) offThreadPtr->fetch_add(1);
                                                    dispatch_group_leave(group);
                                                }];
                    cpd.computeFunction = nil;
                } else {
                    [device newComputePipelineStateWithFunction:kern
                                              completionHandler:^(id<MTLComputePipelineState> state, NSError *err) {
                                                  if (state && !err) completedPtr->fetch_add(1);
                                                  if (!pthread_equal(pthread_self(), caller)) offThreadPtr->fetch_add(1);
                                                  dispatch_group_leave(group);
                                              }];
                }
            }
            CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC)) == 0,
                  "async compute burst timed out");
            CHECK(completed.load() == burst && offThread.load() == burst,
                  "async compute burst: completed=%d offThread=%d", completed.load(), offThread.load());
        }

        // Regression (#971): ObjC exception inside async PSO build must deliver (nil, error) exactly once and release semaphore slot.
        {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block int calls = 0;
            __block id<MTLComputePipelineState> built = (id<MTLComputePipelineState>)(id)[NSNull null];
            __block NSError *asyncErr = nil;
            id bogusFunc = [NSObject new];
            [device newComputePipelineStateWithFunction:(id<MTLFunction>)bogusFunc
                                      completionHandler:^(id<MTLComputePipelineState> state, NSError *err) {
                                          calls++;
                                          built = state;
                                          asyncErr = err;
                                          dispatch_semaphore_signal(done);
                                      }];
            CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0,
                  "async exception compute PSO timed out");
            CHECK(calls == 1 && built == nil && asyncErr != nil,
                  "async exception compute PSO unexpected: calls=%d built=%p err=%p", calls, (__bridge void *)built, (__bridge void *)asyncErr);
        }

        unsetenv("METAL2VULKAN_ASYNC_PSO");
        std::printf("PASS: game_caps_host (async PSO, BC/strict sample caps, newArgumentEncoderWithArguments)\n");
    }
    return 0;
}
