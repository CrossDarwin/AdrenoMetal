// SPDX-License-Identifier: MIT
//! Metal capability answers from the runtime floor and translator's enabled profile.
use metal2vulkan::device::{DeviceProfile, FormatUsage, OpBits};
use metal2vulkan::metal::PixelFormat;
use metal2vulkan::vk;
use metal2vulkan_runtime::Device;

pub const PRIVATE_COUNTS: &[&str] = &[
    "gpuCoreCount",
    "maxVertexAmplificationCount",
    "deviceLinearTextureAlignmentBytes",
    "linearTextureAlignmentBytes",
    "iosurfaceTextureAlignmentBytes",
    "iosurfaceReadOnlyTextureAlignmentBytes",
    "maxVertexBuffers",
    "maxFragmentBuffers",
    "maxComputeBuffers",
    "maxTileBuffers",
    "maxVertexTextures",
    "maxFragmentTextures",
    "maxComputeTextures",
    "maxTileTextures",
    "maxVertexSamplers",
    "maxFragmentSamplers",
    "maxComputeSamplers",
    "maxTileSamplers",
    "maxComputeLocalMemorySizes",
    "maxComputeThreadgroupMemory",
    "maxComputeThreadgroupMemoryAlignmentBytes",
    "maxPredicatedNestingDepth",
    "maxRasterizationRateLayerCount",
    "maxTextureWidth2D",
    "maxTextureHeight2D",
    "maxTextureLayers",
    "maxTotalComputeThreadsPerThreadgroup",
    "maxViewportCount",
];
pub const PRIVATE_FLAGS: &[&str] = &[
    "isFramebufferReadSupported",
    "isLargeMRTSupported",
    "isRGB10A2GammaSupported",
    "supportsBufferWithAddressRanges",
    "supportsBufferWithIOSurface",
    "supportsCommandBufferJump",
    "supportsComputeCompressedTextureWrite",
    "supportsConditionalLoadStore",
    "supportsDynamicAttributeStride",
    "supportsExtendedXR10Formats",
    "supportsFloat16BCubicFiltering",
    "supportsHeapWithAddressRanges",
    "supportsImageBlocks",
    "supportsMemoryOrderAtomics",
    "supportsNativeHardwareFP16",
    "supportsNonSquareTileShaders",
    "supportsProgrammableSamplePositions",
    "supportsResourceDetachBacking",
    "supportsSharedTextureHandles",
    "supportsSIMDReduction",
    "supportsSIMDShuffleAndFill",
    "supportsTexture2DMultisampleArray",
    "supportsTileShaders",
];

/// The row alignment a texture over an IOSurface plane needs. Core Image (`CIMetalTextureCreateFromPaddedIOSurface`) and
/// Metal's stride check refuse a surface whose rows are not a multiple of it, and `IOSurfaceCreate` and `CGBitmapContext`
/// align 8-bit four-channel rows to 16 or 32 bytes (SF Symbol rasterization: 72x52 at 288 bytes, 36x26 and 38x38 at 160).
/// The runtime's texture over a buffer takes any row pitch that is a whole number of texels: in place where the device's
/// linear image takes it, else its copy (`check_over`). Linear textures over buffers keep the device's linear alignment.
pub const IOSURFACE_ROW_ALIGNMENT: u64 = 16;

/// Controls whether macOS GPU families (Mac1=2001, Mac2=2002, Common3=3003) are advertised.
/// Enabled by default; set `METAL2VULKAN_MAC_FAMILY=0` (boot-arg `m2v-mac-family=0`) to withhold.
pub fn mac_family_enabled() -> bool {
    !matches!(std::env::var("METAL2VULKAN_MAC_FAMILY").as_deref(), Ok("0"))
}

pub fn supports_family(arg: u64, mac_family: bool) -> bool {
    [1001, 1002, 1003, 3001, 3002].contains(&arg)
        || (mac_family && [2001, 2002, 3003].contains(&arg))
}

/// Every BC1–BC7 Vulkan format Metal exposes for sampling (matches `metal2vulkan::metal::format`).
pub const BC_SAMPLED_FORMATS: &[vk::Format] = &[
    vk::Format::BC1_RGBA_UNORM_BLOCK,
    vk::Format::BC1_RGBA_SRGB_BLOCK,
    vk::Format::BC2_UNORM_BLOCK,
    vk::Format::BC2_SRGB_BLOCK,
    vk::Format::BC3_UNORM_BLOCK,
    vk::Format::BC3_SRGB_BLOCK,
    vk::Format::BC4_UNORM_BLOCK,
    vk::Format::BC4_SNORM_BLOCK,
    vk::Format::BC5_UNORM_BLOCK,
    vk::Format::BC5_SNORM_BLOCK,
    vk::Format::BC6H_SFLOAT_BLOCK,
    vk::Format::BC6H_UFLOAT_BLOCK,
    vk::Format::BC7_UNORM_BLOCK,
    vk::Format::BC7_SRGB_BLOCK,
];

/// `supportsBCTextureCompression`: true only when the device profile confirms BC1–BC7 sampling.
pub fn supports_bc_texture_compression(profile: &DeviceProfile) -> bool {
    BC_SAMPLED_FORMATS
        .iter()
        .all(|&format| profile.supports_format(format, FormatUsage::SampledImage))
}

/// The answers that need no device.
pub fn fixed_answer(selector: &str) -> Option<u64> {
    match selector {
        "iosurfaceTextureAlignmentBytes" | "iosurfaceReadOnlyTextureAlignmentBytes" => Some(IOSURFACE_ROW_ALIGNMENT),
        _ => None,
    }
}

pub fn answer(device: &Device, selector: &str, arg: u64) -> Result<u64, String> {
    if let Some(value) = fixed_answer(selector) {
        return Ok(value);
    }
    let translator = device.translator();
    let p = translator.metal_properties();
    let profile = translator.profile();
    let l = profile.limits();
    let unsupported = || format!("runtime v2 has no device answer for {selector}");
    let narrow = |v| u32::try_from(v).map_err(|_| format!("device query argument {v} exceeds u32"));
    Ok(match selector {
        "gpuCoreCount" => 1,
        "maxVertexAmplificationCount" => 1,
        "maxThreadgroupMemoryLength" | "maxComputeThreadgroupMemory" => {
            device.max_threadgroup_memory_length() as u64
        }
        "argumentBuffersSupport" => device.argument_buffers_support().as_raw() as u64,
        "readWriteTextureSupport" => device.read_write_texture_support().as_raw() as u64,
        "maxColorAttachments" => l
            .max_color_attachments
            .min(l.max_fragment_output_attachments)
            .min(8) as u64,
        "minConstantBufferAlignmentBytes" => 4,
        "minimumLinearTextureAlignmentForPixelFormat:" => device
            .minimum_linear_texture_alignment(
                PixelFormat::try_from(narrow(arg)?).map_err(|_| "invalid pixel format")?,
            )
            .map_err(|e| format!("linear alignment: {e:?}"))?,
        "deviceLinearReadOnlyTextureAlignmentBytes"
        | "deviceLinearTextureAlignmentBytes"
        | "linearTextureAlignmentBytes" => [
            PixelFormat::BGRA8Unorm,
            PixelFormat::RGBA8Unorm,
            PixelFormat::RGBA16Float,
        ]
        .into_iter()
        .try_fold(16, |a, pf| {
            device
                .minimum_linear_texture_alignment(pf)
                .map(|b| a.max(b))
                .map_err(|e| format!("linear alignment: {e:?}"))
        })?,
        "maxVertexBuffers"
        | "maxFragmentBuffers"
        | "maxComputeBuffers"
        | "maxComputeLocalMemorySizes" => 31,
        "maxVertexTextures" | "maxFragmentTextures" | "maxComputeTextures" => 128,
        "maxVertexSamplers" | "maxFragmentSamplers" | "maxComputeSamplers" => 16,
        "maxTileBuffers"
        | "maxTileTextures"
        | "maxTileSamplers"
        | "maxRasterizationRateLayerCount"
        | "maxPredicatedNestingDepth" => 0,
        "maxComputeThreadgroupMemoryAlignmentBytes" => 16,
        "maxTextureWidth2D" | "maxTextureHeight2D" => p.max_texture_dimension_2d as u64,
        "maxTextureLayers" => l.max_image_array_layers.min(2048) as u64,
        "maxTotalComputeThreadsPerThreadgroup" => p.max_total_threads_per_threadgroup as u64,
        "maxViewportCount" => {
            let raw = device.raw();
            // SAFETY: the runtime holds both handles for this call.
            unsafe {
                raw.instance
                    .get_physical_device_properties(raw.physical_device)
            }
            .limits
            .max_viewports
            .min(16) as u64
        }
        "areRasterOrderGroupsSupported" | "supportsRasterOrderGroups" => {
            profile.fragment().pixel_interlock as u64
        }
        "isDepth24Stencil8PixelFormatSupported" => p.supports_depth24_stencil8 as u64,
        "supports32BitFloatFiltering" => p.supports_32bit_float_filtering as u64,
        "supportsBCTextureCompression" => supports_bc_texture_compression(profile) as u64,
        "supportsNativeHardwareFP16" => profile
            .enabled()
            .features
            .contains(&metal2vulkan::device::VkFeature::ShaderFloat16)
            as u64,
        "supportsTextureSampleCount:" => device.supports_texture_sample_count(narrow(arg)?) as u64,
        "supportsTexture2DMultisampleArray" => [2, 4]
            .into_iter()
            .any(|n| device.supports_texture_sample_count(n))
            as u64,
        "isLargeMRTSupported" => {
            (l.max_color_attachments
                .min(l.max_fragment_output_attachments)
                >= 8) as u64
        }
        "supportsSamplerReductionMode" => profile
            .enabled()
            .features
            .contains(&metal2vulkan::device::VkFeature::SamplerFilterMinmax)
            as u64,
        "supportsSIMDGroup" => (p.simd.kernel.cross_lane != OpBits::NONE) as u64,
        "supportsSIMDReduction" => p.simd.kernel.cross_lane.contains(OpBits::ARITHMETIC) as u64,
        "supportsSIMDShuffleAndFill" => (p.simd.kernel.cross_lane.contains(OpBits::SHUFFLE)
            && p.simd.kernel.cross_lane.contains(OpBits::SHUFFLE_RELATIVE))
            as u64,
        "supportsPrimitiveType:" => (arg <= 4) as u64,
        "supportsTextureWriteRoundingMode:" => {
            metal2vulkan::metal::TextureWriteRoundingMode::from_raw(arg).is_ok() as u64
        }
        "supportsVertexAmplificationCount:" => (arg == 1) as u64,
        // Keep the frontend's existing OS compatibility families, plus Mac1/Mac2/Common3 when enabled (m2v-mac-family=1).
        "supportsFamily:" => supports_family(arg, mac_family_enabled()) as u64,
        "isFramebufferReadSupported" => 1,
        "isRGB10A2GammaSupported"
        | "supportsMemorylessRenderTargets"
        | "supportsTileShaders"
        | "supportsImageBlocks"
        | "supportsNonSquareTileShaders"
        | "supportsYCBCRFormats12"
        | "supportsYCBCRPackedFormats12"
        | "supportsExtendedXR10Formats"
        | "supportsFloat16BCubicFiltering"
        | "areProgrammableSamplePositionsSupported"
        | "supportsProgrammableSamplePositions"
        | "supportsRasterizationRateMapWithLayerCount:"
        | "supportsCommandBufferJump"
        | "supportsComputeCompressedTextureWrite"
        | "supportsConditionalLoadStore"
        | "supportsDynamicAttributeStride"
        | "supportsMemoryOrderAtomics"
        | "supportsResourceDetachBacking"
        | "supportsSharedTextureHandles"
        | "supportsBufferWithAddressRanges"
        | "supportsBufferWithIOSurface"
        | "supportsHeapWithAddressRanges" => 0,
        _ => return Err(unsupported()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iosurface_row_alignment_is_16_and_linear_alignment_stays_the_runtimes() {
        assert_eq!(fixed_answer("iosurfaceTextureAlignmentBytes"), Some(16));
        assert_eq!(fixed_answer("iosurfaceReadOnlyTextureAlignmentBytes"), Some(16));
        assert_eq!(IOSURFACE_ROW_ALIGNMENT, 16);
        for linear in [
            "linearTextureAlignmentBytes",
            "deviceLinearTextureAlignmentBytes",
            "deviceLinearReadOnlyTextureAlignmentBytes",
            "minimumLinearTextureAlignmentForPixelFormat:",
        ] {
            assert_eq!(fixed_answer(linear), None, "{linear}");
        }
    }

    #[test]
    fn mac_family_toggle_controls_mac_and_common3_families() {
        for base in [1001, 1002, 1003, 3001, 3002] {
            assert!(supports_family(base, false), "base family {base}");
            assert!(supports_family(base, true), "base family {base}");
        }
        for mac in [2001, 2002, 3003] {
            assert!(!supports_family(mac, false), "mac family {mac} withheld");
            assert!(supports_family(mac, true), "mac family {mac} enabled");
        }
        for unsupported in [1004, 1005, 1009, 5001] {
            assert!(!supports_family(unsupported, true), "family {unsupported} must stay off");
        }
    }

    #[test]
    fn bc_texture_compression_requires_all_bc1_through_bc7_sampled_formats() {
        use metal2vulkan::device::{
            ApiVersion, Device as TranslatorDevice, DeviceDescription, DevicePolicy,
            FormatProperties, VkFeature,
        };

        let make_profile = |formats: &[vk::Format]| {
            let mut desc = DeviceDescription::new(ApiVersion::V1_3);
            desc.limits.max_push_constants_size = 128;
            desc.features.insert(VkFeature::BufferDeviceAddress);
            desc.features.insert(VkFeature::ShaderInt64);
            for &fmt in formats {
                desc.formats.formats.insert(
                    fmt,
                    FormatProperties::from_legacy(
                        vk::FormatFeatureFlags::empty(),
                        vk::FormatFeatureFlags::SAMPLED_IMAGE,
                        vk::FormatFeatureFlags::empty(),
                    ),
                );
            }
            TranslatorDevice::from_queries(desc, DevicePolicy::default())
                .expect("translator device from queries")
        };

        let none = make_profile(&[]);
        assert!(!supports_bc_texture_compression(none.profile()));

        let partial = make_profile(&BC_SAMPLED_FORMATS[..BC_SAMPLED_FORMATS.len() - 1]);
        assert!(!supports_bc_texture_compression(partial.profile()));

        let full = make_profile(BC_SAMPLED_FORMATS);
        assert!(supports_bc_texture_compression(full.profile()));
    }

    #[test]
    fn every_registered_selector_has_a_match_arm_in_answer() {
        let source = include_str!("NativeMetalCapabilities.rs");
        let answer_body = source
            .split("pub fn answer(")
            .nth(1)
            .expect("answer function body");
        let answer_body = answer_body
            .split("#[cfg(test)]")
            .next()
            .expect("answer before tests");
        let mut missing = Vec::new();
        for selector in PRIVATE_COUNTS
            .iter()
            .chain(PRIVATE_FLAGS.iter())
            .copied()
            .chain(crate::objects::PUBLIC_ANSWERS.iter().map(|(s, _)| *s))
        {
            let needle = format!("\"{selector}\"");
            if fixed_answer(selector).is_none() && !answer_body.contains(&needle) {
                missing.push(selector);
            }
        }
        assert!(
            missing.is_empty(),
            "registered selectors missing from capabilities::answer: {missing:?}"
        );
    }
}
