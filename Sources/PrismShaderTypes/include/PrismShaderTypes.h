#ifndef PRISM_SHADER_TYPES_H
#define PRISM_SHADER_TYPES_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
typedef float2 prism_float2;
#else
#include <simd/simd.h>
#include <stddef.h>
#include <stdint.h>
typedef simd_float2 prism_float2;
#endif

/* Compile-time specialization function-constant indices shared across Swift and Metal. */
#define PRISM_FC_DEINTERLACE_MODE 0
#define PRISM_FC_COMPOSITE_MODE   1
#define PRISM_FC_FILTER_MODE      2
#define PRISM_FC_HAS_COLOR_CONV   3
#define PRISM_FC_HAS_EFFECTS      4
#define PRISM_FC_CRT_SCANLINES    5
#define PRISM_FC_CRT_PHOSPHOR     6
#define PRISM_FC_HAS_TRANSFORM    7
#define PRISM_FC_HAS_SHARPNESS    8

/* Output color space / encoding modes (RenderUniforms.outputMode). */
#define PRISM_OUTPUT_SDR_SRGB              0u
#define PRISM_OUTPUT_SDR_P3                1u
#define PRISM_OUTPUT_EDR_P3                2u
#define PRISM_OUTPUT_BT2020_PQ             3u
#define PRISM_OUTPUT_LINEAR_P3_DEFERRED_PQ 4u
#define PRISM_OUTPUT_EDR_P3_SIGNED         5u

/* Effect bitmask flags (RenderUniforms.effectFlags). */
#define PRISM_FX_SCANLINES    1u  /* 1 << 0 */
#define PRISM_FX_CRT_PHOSPHOR 2u  /* 1 << 1 */
#define PRISM_FX_LCD_GRID     4u  /* 1 << 2 */
#define PRISM_FX_MONOCHROME   8u  /* 1 << 3 */
#define PRISM_FX_VIVID        16u /* 1 << 4 */
#define PRISM_FX_CUBE_LUT     32u /* 1 << 5 */
#define PRISM_FX_PICTURE      64u /* 1 << 6 */

/* Transfer function modes (RenderUniforms.transferMode). */
#define PRISM_TRANSFER_SDR 0u
#define PRISM_TRANSFER_PQ  1u
#define PRISM_TRANSFER_HLG 2u

/* Color primaries modes (RenderUniforms.colorPrimariesMode). */
#define PRISM_PRIMARIES_REC709  0u
#define PRISM_PRIMARIES_P3      1u
#define PRISM_PRIMARIES_REC2020 2u

/* YCbCr matrix modes (RenderUniforms.ycbcrMatrixMode). */
#define PRISM_MATRIX_BT709  0u
#define PRISM_MATRIX_BT601  1u
#define PRISM_MATRIX_BT2020 2u

/* YCbCr range / bit-depth modes (RenderUniforms.ycbcrRangeMode). */
#define PRISM_RANGE_VIDEO_8BIT  0u
#define PRISM_RANGE_FULL_8BIT   1u
#define PRISM_RANGE_VIDEO_10BIT 2u
#define PRISM_RANGE_FULL_10BIT  3u

typedef struct {
    prism_float2 scale;               /* Aspect-ratio scaling in NDC */
    prism_float2 uvOrigin;            /* Source UV crop origin (0,0 = uncropped) */
    prism_float2 uvSize;              /* Source UV crop extent (1,1 = uncropped) */
    prism_float2 chromaOffset;        /* Normalized UV offset from luma pixel center to chroma sample site */
    uint32_t videoWidth;              /* Source pixel width */
    uint32_t videoHeight;             /* Source pixel height */
    uint32_t targetWidth;             /* Destination drawable/texture width */
    uint32_t targetHeight;            /* Destination drawable/texture height */
    uint32_t ycbcrRangeMode;          /* 0 = 8-bit video, 1 = 8-bit full, 2 = 10-bit MSB video, 3 = 10-bit MSB full */
    uint32_t ycbcrMatrixMode;         /* 0 = BT.709, 1 = BT.601, 2 = BT.2020 */
    uint32_t effectFlags;             /* 1=Scanlines, 2=CRTPhosphor, 4=LCDGrid, 8=Mono, 16=Vivid, 32=CubeLUT, 64=Picture */
    uint32_t transformFlags;          /* Bits 0-1: quarter turns CW (0..3), Bit 2: flipH, Bit 3: flipV */
    uint32_t colorPrimariesMode;      /* 0 = Rec.709/sRGB, 1 = Display P3, 2 = Rec.2020 */
    uint32_t transferMode;            /* 0 = SDR, 1 = HDR10 (PQ ST.2084), 2 = HLG (Rec.2100) */
    uint32_t outputMode;              /* 0 = SDR sRGB, 1 = SDR Display P3, 2 = EDR P3, 3 = BT.2020 PQ, 4 = Extended Linear P3 (deferred BT.2020 PQ), 5 = EDR P3, signed (custom shader follows) */
    float edrHeadroom;                /* Display EDR headroom (>= 1.0) */
    float scanlineIntensity;
    float scanlineWeight;
    float phosphorIntensity;
    float phosphorGlow;
    float lcdGridIntensity;
    float monochromeIntensity;
    float monochromeTint;
    float vividIntensity;
    float vividContrast;
    float cubeIntensity;
    float lutSize;                    /* 3D LUT dimension (e.g. 33.0) */
    float timeSeconds;                /* Elapsed time for CRT raster & phosphor excitation */
    float pictureBrightness;          /* -0.5 ... +0.5 */
    float pictureContrast;            /*  0.5 ...  1.5 */
    float pictureGamma;               /*  0.6 ...  1.6 */
    float pictureSaturation;          /*  0.0 ...  2.0 */
    float lutDomainMinR;              /* .cube DOMAIN_MIN (default 0.0) */
    float lutDomainMinG;
    float lutDomainMinB;
    float lutDomainInvRangeR;         /* 1.0 / (DOMAIN_MAX - DOMAIN_MIN) (default 1.0) */
    float lutDomainInvRangeG;
    float lutDomainInvRangeB;
    float sharpness;                  /* 0.0 ... 1.0 contrast-adaptive luma sharpness */
} RenderUniforms;

typedef struct {
    float intensity;                  /* Shader Mix slider (0.0 .. 1.0) */
    float time;                       /* Elapsed seconds since launch */
    prism_float2 resolution;          /* Render target size in pixels */
} CustomEffectUniforms;

typedef struct {
    uint32_t isLinearHDR;             /* 1 = Extended Linear HDR (1.0 = 203 nits), 0 = SDR transfer-encoded [0, 1] */
    uint32_t outputMode;              /* 0 = SDR sRGB, 1 = SDR Display P3, 2 = EDR Linear P3, 3 = HDR10 Linear P3 (BT.2020 PQ-encoded after shader) */
    float edrHeadroom;                /* Display EDR headroom (>= 1.0) */
    float _reserved;                  /* 0.0 (16-byte alignment padding) */
} CustomEffectHDRExtension;

#ifndef __METAL_VERSION__
_Static_assert(sizeof(RenderUniforms) == 176, "RenderUniforms must match expected 176-byte aligned size");
_Static_assert(sizeof(CustomEffectUniforms) == 16, "CustomEffectUniforms must match expected 16-byte aligned size");
_Static_assert(sizeof(CustomEffectHDRExtension) == 16, "CustomEffectHDRExtension must match expected 16-byte aligned size");

static inline size_t prism_render_uniforms_c_size(void) {
    return sizeof(RenderUniforms);
}

static inline size_t prism_custom_effect_uniforms_c_size(void) {
    return sizeof(CustomEffectUniforms);
}

static inline size_t prism_custom_effect_hdr_extension_c_size(void) {
    return sizeof(CustomEffectHDRExtension);
}
#endif

#endif /* PRISM_SHADER_TYPES_H */
