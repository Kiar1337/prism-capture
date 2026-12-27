#include <metal_stdlib>
#include "PrismShaderTypes.h"
using namespace metal;

// Compile-time specialization constants eliminate dead branches and reduce register pressure
// on Apple Silicon GPUs when only a subset of display and effect stages are active.
constant uint FC_DEINTERLACE_MODE [[function_constant(PRISM_FC_DEINTERLACE_MODE)]];  // 0 = Off, 1 = Blend, 2 = Bob
constant uint FC_COMPOSITE_MODE   [[function_constant(PRISM_FC_COMPOSITE_MODE)]];    // 0 = Off, 1 = Mild, 2 = Strong
constant uint FC_FILTER_MODE      [[function_constant(PRISM_FC_FILTER_MODE)]];       // 0 = Bicubic, 1 = Smooth, 2 = Pixel
constant bool FC_HAS_COLOR_CONV   [[function_constant(PRISM_FC_HAS_COLOR_CONV)]];    // false = Rec.709 SDR fast path
constant bool FC_HAS_EFFECTS      [[function_constant(PRISM_FC_HAS_EFFECTS)]];       // Picture / 3D LUT / Vivid / Mono / LCD Grid
constant bool FC_CRT_SCANLINES    [[function_constant(PRISM_FC_CRT_SCANLINES)]];     // CRT electron-beam scanlines
constant bool FC_CRT_PHOSPHOR     [[function_constant(PRISM_FC_CRT_PHOSPHOR)]];      // CRT aperture grille + halation
constant bool FC_HAS_TRANSFORM    [[function_constant(PRISM_FC_HAS_TRANSFORM)]];     // Rotate / Flip (TATE mode)
constant bool FC_HAS_SHARPNESS    [[function_constant(PRISM_FC_HAS_SHARPNESS)]];     // Contrast-adaptive luma sharpness

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

inline float2 applyTransformUV(float2 uv, uint32_t transformFlags) {
    if (!FC_HAS_TRANSFORM || transformFlags == 0u) {
        return uv;
    }
    float2 t = uv;
    if ((transformFlags & 4u) != 0u) { t.x = 1.0 - t.x; }
    if ((transformFlags & 8u) != 0u) { t.y = 1.0 - t.y; }
    uint32_t rot = transformFlags & 3u;
    if (rot == 1u) {
        return float2(t.y, 1.0 - t.x); // 90 deg CW
    } else if (rot == 2u) {
        return float2(1.0 - t.x, 1.0 - t.y); // 180 deg
    } else if (rot == 3u) {
        return float2(1.0 - t.y, t.x); // 270 deg CW
    }
    return t;
}

vertex VertexOut vertexPassThrough(uint vertexID [[vertex_id]],
                                   constant RenderUniforms &uniforms [[buffer(0)]]) {
    const float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 texCoords[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    VertexOut out;
    out.position = float4(positions[vertexID] * uniforms.scale, 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    return out;
}

// MARK: - Color Space & YCbCr Conversion

inline half3 ycbcrToRGBHalf(half y, half cb, half cr, uint32_t rangeMode, uint32_t matrixMode) {
    float yf = float(y);
    float cbf = float(cb);
    float crf = float(cr);
    float yAdj, cbAdj, crAdj;

    if (rangeMode == 2u) {
        // 10-bit MSB-aligned video range (CoreVideo x420 / x422 in r16Unorm/rg16Unorm):
        // Y: [64<<6 .. 940<<6] = [4096 .. 60160] (span 56064); CbCr: [64<<6 .. 960<<6], zero = 512<<6 = 32768 (span 57344)
        yAdj = (yf - (4096.0 / 65535.0)) * (65535.0 / 56064.0);
        cbAdj = (cbf - (32768.0 / 65535.0)) * (65535.0 / 57344.0);
        crAdj = (crf - (32768.0 / 65535.0)) * (65535.0 / 57344.0);
    } else if (rangeMode == 3u) {
        // 10-bit MSB-aligned full range (CoreVideo xf20 / xf22): [0 .. 1023<<6] = [0 .. 65472], zero = 32768
        yAdj = yf * (65535.0 / 65472.0);
        cbAdj = (cbf - (32768.0 / 65535.0)) * (65535.0 / 65472.0);
        crAdj = (crf - (32768.0 / 65535.0)) * (65535.0 / 65472.0);
    } else if (rangeMode == 1u) {
        // 8-bit full range (420f): CoreVideo neutral chroma is 128/255 (~0.50196), not 0.5
        yAdj = yf;
        cbAdj = cbf - (128.0 / 255.0);
        crAdj = crf - (128.0 / 255.0);
    } else {
        // 8-bit video range (420v / 2vuy / yuvs): Y [16..235], CbCr [16..240]
        yAdj = (yf - (16.0 / 255.0)) * (255.0 / 219.0);
        cbAdj = (cbf - (128.0 / 255.0)) * (255.0 / 224.0);
        crAdj = (crf - (128.0 / 255.0)) * (255.0 / 224.0);
    }

    float r, g, b;
    if (matrixMode == 1u) {
        // BT.601 (SD / NTSC / PAL)
        r = yAdj + 1.402 * crAdj;
        g = yAdj - 0.344136 * cbAdj - 0.714136 * crAdj;
        b = yAdj + 1.772 * cbAdj;
    } else if (matrixMode == 2u) {
        // BT.2020 (UHD / HDR10 / HLG)
        r = yAdj + 1.4746 * crAdj;
        g = yAdj - 0.164553 * cbAdj - 0.571353 * crAdj;
        b = yAdj + 1.8814 * cbAdj;
    } else {
        // BT.709 (HD)
        r = yAdj + 1.5748 * crAdj;
        g = yAdj - 0.187324 * cbAdj - 0.468124 * crAdj;
        b = yAdj + 1.8556 * cbAdj;
    }
    return half3(clamp(float3(r, g, b), 0.0, 1.0));
}

inline half3 srgbToLinearHalf(half3 c) {
    half3 low = c * half(1.0 / 12.92);
    half3 high = pow((max(c, half(0.0)) + half(0.055)) * half(1.0 / 1.055), half(2.4));
    return select(high, low, c <= half(0.04045));
}

inline half3 linearToSRGBHalf(half3 c) {
    half3 v = clamp(c, half(0.0), half(1.0));
    half3 low = v * half(12.92);
    half3 high = half(1.055) * pow(v, half(1.0 / 2.4)) - half(0.055);
    return select(high, low, v <= half(0.0031308));
}

inline float3 srgbToLinear(float3 c) {
    float3 low = c / 12.92;
    float3 high = pow((max(c, 0.0) + 0.055) / 1.055, 2.4);
    return select(high, low, c <= 0.04045);
}

inline float3 linearToSRGB(float3 c) {
    float3 v = clamp(c, 0.0, 1.0);
    float3 low = v * 12.92;
    float3 high = 1.055 * pow(v, 1.0 / 2.4) - 0.055;
    return select(high, low, v <= 0.0031308);
}

inline float3 pqToLinearEDR(float3 pq) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;

    float3 v = pow(clamp(pq, 0.0, 1.0), 1.0 / m2);
    float3 num = max(v - c1, 0.0);
    float3 den = max(c2 - c3 * v, 1e-6);
    float3 linearNits01 = pow(num / den, 1.0 / m1);
    return linearNits01 * (10000.0 / 203.0);
}

inline float3 hlgToLinearEDR(float3 hlg) {
    const float a = 0.17883277;
    const float b = 0.28466892;
    const float c = 0.55991073;

    float3 e = clamp(hlg, 0.0, 1.0);
    float3 low = (e * e) / 3.0;
    float3 high = (exp((e - c) / a) + b) / 12.0;
    float3 scene = select(high, low, e <= 0.5);
    float ys = dot(scene, float3(0.2627, 0.6780, 0.0593));
    float ootf = pow(max(ys, 1e-6), 0.2);
    // ITU-R BT.2100 1000-nit reference HLG (gamma = 1.2) normalized to 203-nit EDR white:
    // HLG nominal white (E' = 0.75) maps to 1.000 EDR (203 nits), matching pqToLinearEDR.
    return scene * ootf * (1000.0 / 203.0);
}

inline float3 convertGamut(float3 linearRGB, uint32_t srcPrimaries, uint32_t dstTarget) {
    if (dstTarget == 0u) {
        if (srcPrimaries == 2u) {
            return float3(
                1.660491 * linearRGB.r - 0.587641 * linearRGB.g - 0.072850 * linearRGB.b,
                -0.124550 * linearRGB.r + 1.132900 * linearRGB.g - 0.008349 * linearRGB.b,
                -0.018151 * linearRGB.r - 0.100579 * linearRGB.g + 1.118730 * linearRGB.b
            );
        } else if (srcPrimaries == 1u) {
            return float3(
                1.224940 * linearRGB.r - 0.224940 * linearRGB.g,
                -0.042057 * linearRGB.r + 1.042057 * linearRGB.g,
                -0.019638 * linearRGB.r - 0.078636 * linearRGB.g + 1.098274 * linearRGB.b
            );
        }
        return linearRGB;
    } else if (dstTarget == 3u) {
        // Linear BT.2020 target for HDR10 PQ recordings/snapshots. Deferred-PQ mode 4 takes the
        // Display P3 branch below and reaches BT.2020 in fragmentEncodePQ.
        if (srcPrimaries == 0u) {
            return float3(
                0.627404 * linearRGB.r + 0.329283 * linearRGB.g + 0.043313 * linearRGB.b,
                0.069097 * linearRGB.r + 0.919540 * linearRGB.g + 0.011362 * linearRGB.b,
                0.016391 * linearRGB.r + 0.088013 * linearRGB.g + 0.895595 * linearRGB.b
            );
        } else if (srcPrimaries == 1u) {
            return float3(
                0.753833 * linearRGB.r + 0.198597 * linearRGB.g + 0.047570 * linearRGB.b,
                0.045744 * linearRGB.r + 0.941777 * linearRGB.g + 0.012479 * linearRGB.b,
                -0.001210 * linearRGB.r + 0.017601 * linearRGB.g + 0.983609 * linearRGB.b
            );
        }
        return linearRGB;
    } else {
        if (srcPrimaries == 0u) {
            return float3(
                0.822462 * linearRGB.r + 0.177538 * linearRGB.g,
                0.033194 * linearRGB.r + 0.966806 * linearRGB.g,
                0.017083 * linearRGB.r + 0.072397 * linearRGB.g + 0.910520 * linearRGB.b
            );
        } else if (srcPrimaries == 2u) {
            return float3(
                1.343578 * linearRGB.r - 0.282180 * linearRGB.g - 0.061399 * linearRGB.b,
                -0.065297 * linearRGB.r + 1.075788 * linearRGB.g - 0.010491 * linearRGB.b,
                0.002822 * linearRGB.r - 0.019598 * linearRGB.g + 1.016777 * linearRGB.b
            );
        }
        return linearRGB;
    }
}

// Fast-math-safe binary16 finite check (exponent 0x7C00 iff NaN or +/-Inf).
inline half sanitizeFiniteHalf(half v) {
    return ((as_type<ushort>(v) & 0x7C00u) != 0x7C00u) ? v : half(0.0);
}

inline half3 sanitizeFiniteHalf3(half3 v) {
    return half3(sanitizeFiniteHalf(v.x), sanitizeFiniteHalf(v.y), sanitizeFiniteHalf(v.z));
}

// Sign-preserving extended sRGB transfer (scRGB): exact sRGB on [0, 1], smooth & monotonic above 1.0,
// odd-symmetric for negative out-of-gamut Rec.709 coordinates so BT.2020/P3 colors round-trip intact.
inline float3 linearToSDRReferred(float3 c) {
    float3 a = abs(c);
    float3 low = a * 12.92;
    float3 high = 1.055 * pow(max(a, 0.0031308), 1.0 / 2.4) - 0.055;
    float3 mag = select(high, low, a <= 0.0031308);
    return select(-mag, mag, c >= 0.0);
}

inline float3 sdrReferredToLinear(float3 c) {
    float3 a = abs(c);
    float3 low = a / 12.92;
    float3 high = pow((max(a, 0.04045) + 0.055) / 1.055, 2.4);
    float3 mag = select(high, low, a <= 0.04045);
    return select(-mag, mag, c >= 0.0);
}

inline half3 finalizeLinearColorSpaceHalf(float3 linearRGB, uint32_t srcPrimaries, constant RenderUniforms &u) {
    float headroom = max(u.edrHeadroom, 1.0);
    linearRGB = convertGamut(linearRGB, srcPrimaries, u.outputMode);
    if (u.outputMode == 4u) {
        // Deferred PQ: linear Display P3, matching what custom shaders see in the preview. Signed
        // values keep BT.2020 colors outside P3 intact until fragmentEncodePQ.
        return half3(linearRGB);
    }
    // Mode 5 (EDR preview feeding a custom shader) keeps signed values too, so the shader sees the
    // same colors as in a recording. The preview layer is extended-linear, so negatives are valid.
    if (u.outputMode != 5u) {
        linearRGB = max(linearRGB, 0.0);
    }

    // Smooth C1-continuous Reinhard shoulder for display/snapshot targets (modes 0-2 and 5).
    // PQ recordings (mode 3) preserve full 10,000-nit headroom.
    if (u.transferMode != 0u && u.outputMode != 3u) {
        float peak = max3(linearRGB.r, linearRGB.g, linearRGB.b);
        float knee = headroom * 0.8;
        if (peak > knee) {
            float span = max(headroom - knee, 1e-4);
            float excess = peak - knee;
            float compressed = knee + span * (excess / (excess + span));
            linearRGB *= (compressed / max(peak, 1e-6));
        }
    }

    if (u.outputMode >= 2u) {
        return half3(linearRGB);
    }
    return half3(linearToSRGB(linearRGB));
}

inline half3 finalizeLinearColorSpaceHalf(float3 linearRGB, constant RenderUniforms &u) {
    return finalizeLinearColorSpaceHalf(linearRGB, u.colorPrimariesMode, u);
}

inline half3 finalizeColorSpaceHalf(half3 signalRGB, constant RenderUniforms &u) {
    if (!FC_HAS_COLOR_CONV) {
        return clamp(signalRGB, half(0.0), half(1.0));
    }

    float3 sig = float3(signalRGB);
    float3 linearRGB;
    if (u.transferMode == 1u) {
        linearRGB = pqToLinearEDR(sig);
    } else if (u.transferMode == 2u) {
        linearRGB = hlgToLinearEDR(sig);
    } else {
        linearRGB = srgbToLinear(clamp(sig, 0.0, 1.0));
    }
    return finalizeLinearColorSpaceHalf(linearRGB, u);
}

// Callers must pass finite values (see sanitizeFiniteHalf3).
inline half3 linearBT2020ToPQHalf(float3 linear2020) {
    float3 bt2020 = max(linear2020, 0.0);
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 y = pow(clamp(bt2020 * (203.0 / 10000.0), 0.0, 1.0), m1);
    float3 pq = pow((c1 + c2 * y) / (1.0 + c3 * y), m2);
    return half3(clamp(pq, 0.0, 1.0));
}

// Final output encoding, applied after effects and CRT optics. Modes 0-2, 5 and deferred-PQ mode 4
// pass through unchanged; mode 3 encodes extended-linear BT.2020 (1.0 = 203-nit white) to ST.2084 PQ.
inline half3 encodeOutputHalf(half3 color, constant RenderUniforms &u) {
    if (u.outputMode != 3u) {
        return color;
    }
    return linearBT2020ToPQHalf(float3(sanitizeFiniteHalf3(color)));
}

// MARK: - Stage A: Source-Resolution Decode, Deinterlace & Composite Sharpness
// Runs at native source dimensions (e.g. 1280x720 or 1920x1080) inside the same command buffer,
// avoiding redundant 4:2:2/composite/deinterlace work across 11M+ Retina output pixels.

inline half compositeSharpLumaHalf(half yCenter, half yAvg) {
    if (FC_COMPOSITE_MODE == 0u) {
        return yCenter;
    }
    half amount = (FC_COMPOSITE_MODE == 2u) ? half(0.55) : half(0.30);
    half diff = clamp(yCenter - yAvg, half(-0.09), half(0.09));
    return clamp(yCenter + diff * amount, half(0.0), half(1.0));
}

inline half3 decodePacked422Pixel(texture2d<half, access::sample> packedTex,
                                  int sx,
                                  int sy,
                                  int maxX,
                                  int maxY,
                                  float invW,
                                  float invH,
                                  float2 chromaOffset,
                                  uint32_t rangeMode,
                                  uint32_t matrixMode,
                                  bool isUYVY) {
    half4 t = packedTex.read(uint2(uint(sx) >> 1, uint(sy)));
    half yVal = isUYVY ? (((sx & 1) != 0) ? t.a : t.g)
                       : (((sx & 1) != 0) ? t.b : t.r);

    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 chromaCoord = float2((float(sx) + 0.5) * invW, (float(sy) + 0.5) * invH) + chromaOffset;
    half4 chroma = packedTex.sample(linearS, chromaCoord);

    if (FC_COMPOSITE_MODE > 0u) {
        int sxL = max(sx - 1, 0);
        int sxR = min(sx + 1, maxX);
        int syU = max(sy - 1, 0);
        int syD = min(sy + 1, maxY);
        uint mx = uint(sx) >> 1;
        uint mxL = uint(sxL) >> 1;
        uint mxR = uint(sxR) >> 1;
        half4 tL = (mxL == mx) ? t : packedTex.read(uint2(mxL, uint(sy)));
        half4 tR = (mxR == mx) ? t : packedTex.read(uint2(mxR, uint(sy)));
        half4 tU = packedTex.read(uint2(mx, uint(syU)));
        half4 tD = packedTex.read(uint2(mx, uint(syD)));

        half yL = isUYVY ? (((sxL & 1) != 0) ? tL.a : tL.g) : (((sxL & 1) != 0) ? tL.b : tL.r);
        half yR = isUYVY ? (((sxR & 1) != 0) ? tR.a : tR.g) : (((sxR & 1) != 0) ? tR.b : tR.r);
        half yU = isUYVY ? (((sx  & 1) != 0) ? tU.a : tU.g) : (((sx  & 1) != 0) ? tU.b : tU.r);
        half yD = isUYVY ? (((sx  & 1) != 0) ? tD.a : tD.g) : (((sx  & 1) != 0) ? tD.b : tD.r);
        half yAvg = half(0.25) * (yL + yR + yU + yD);
        yVal = compositeSharpLumaHalf(yVal, yAvg);

        float cdx = 2.0 * invW;
        half4 cL = packedTex.sample(linearS, chromaCoord - float2(cdx, 0.0));
        half4 cR = packedTex.sample(linearS, chromaCoord + float2(cdx, 0.0));
        if (FC_COMPOSITE_MODE == 2u) {
            half4 cL2 = packedTex.sample(linearS, chromaCoord - float2(2.0 * cdx, 0.0));
            half4 cR2 = packedTex.sample(linearS, chromaCoord + float2(2.0 * cdx, 0.0));
            chroma = half(0.15) * cL2 + half(0.20) * cL + half(0.30) * chroma + half(0.20) * cR + half(0.15) * cR2;
        } else {
            chroma = half(0.25) * cL + half(0.50) * chroma + half(0.25) * cR;
        }
    }

    return isUYVY ? ycbcrToRGBHalf(yVal, chroma.r, chroma.b, rangeMode, matrixMode)
                  : ycbcrToRGBHalf(yVal, chroma.g, chroma.a, rangeMode, matrixMode);
}

inline half3 decodeNV12Pixel(texture2d<half, access::sample> yTex,
                             texture2d<half, access::sample> uvTex,
                             int sx,
                             int sy,
                             int maxX,
                             int maxY,
                             float invW,
                             float invH,
                             float2 chromaOffset,
                             uint32_t rangeMode,
                             uint32_t matrixMode) {
    half yVal = yTex.read(uint2(uint(sx), uint(sy))).r;
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 coord = float2((float(sx) + 0.5) * invW, (float(sy) + 0.5) * invH) + chromaOffset;
    half2 uv;

    if (FC_COMPOSITE_MODE > 0u) {
        uv = uvTex.sample(linearS, coord).rg;
        half yL = yTex.read(uint2(uint(max(sx - 1, 0)), uint(sy))).r;
        half yR = yTex.read(uint2(uint(min(sx + 1, maxX)), uint(sy))).r;
        half yU = yTex.read(uint2(uint(sx), uint(max(sy - 1, 0)))).r;
        half yD = yTex.read(uint2(uint(sx), uint(min(sy + 1, maxY)))).r;
        half yAvg = half(0.25) * (yL + yR + yU + yD);
        yVal = compositeSharpLumaHalf(yVal, yAvg);

        float cdx = 2.0 * invW;
        half2 uvL = uvTex.sample(linearS, coord - float2(cdx, 0.0)).rg;
        half2 uvR = uvTex.sample(linearS, coord + float2(cdx, 0.0)).rg;
        if (FC_COMPOSITE_MODE == 2u) {
            half2 uvL2 = uvTex.sample(linearS, coord - float2(2.0 * cdx, 0.0)).rg;
            half2 uvR2 = uvTex.sample(linearS, coord + float2(2.0 * cdx, 0.0)).rg;
            uv = half(0.15) * uvL2 + half(0.20) * uvL + half(0.30) * uv + half(0.20) * uvR + half(0.15) * uvR2;
        } else {
            uv = half(0.25) * uvL + half(0.50) * uv + half(0.25) * uvR;
        }
    } else if (FC_FILTER_MODE == 0u) {
        // 9-tap Catmull-Rom chroma reconstruction prevents blocky/blurred 4:2:0 color edges.
        float cw = max(float(uvTex.get_width()), 1.0);
        float ch = max(float(uvTex.get_height()), 1.0);
        float cinvW = 1.0 / cw;
        float cinvH = 1.0 / ch;
        float2 halfTexel = float2(0.5 * cinvW, 0.5 * cinvH);
        float2 uvMax = max(halfTexel, float2(1.0) - halfTexel);

        float px = coord.x * cw - 0.5;
        float py = coord.y * ch - 0.5;
        float ix = floor(px);
        float iy = floor(py);
        float f = px - ix;
        float f2 = f * f;
        float f3 = f2 * f;
        half4 wx = half4(
            half(-0.5 * f + f2 - 0.5 * f3),
            half(1.0 - 2.5 * f2 + 1.5 * f3),
            half(0.5 * f + 2.0 * f2 - 1.5 * f3),
            half(-0.5 * f2 + 0.5 * f3)
        );
        float g = py - iy;
        float g2 = g * g;
        float g3 = g2 * g;
        half4 wy = half4(
            half(-0.5 * g + g2 - 0.5 * g3),
            half(1.0 - 2.5 * g2 + 1.5 * g3),
            half(0.5 * g + 2.0 * g2 - 1.5 * g3),
            half(-0.5 * g2 + 0.5 * g3)
        );

        half wx12 = wx.y + wx.z;
        half wy12 = wy.y + wy.z;
        float u0 = clamp((ix - 0.5) * cinvW, halfTexel.x, uvMax.x);
        float u12 = clamp((ix + 0.5 + float(wx.z / wx12)) * cinvW, halfTexel.x, uvMax.x);
        float u3 = clamp((ix + 2.5) * cinvW, halfTexel.x, uvMax.x);
        float v0 = clamp((iy - 0.5) * cinvH, halfTexel.y, uvMax.y);
        float v12 = clamp((iy + 0.5 + float(wy.z / wy12)) * cinvH, halfTexel.y, uvMax.y);
        float v3 = clamp((iy + 2.5) * cinvH, halfTexel.y, uvMax.y);

        half2 r0 = uvTex.sample(linearS, float2(u0,  v0 )).rg * wx.x
                 + uvTex.sample(linearS, float2(u12, v0 )).rg * wx12
                 + uvTex.sample(linearS, float2(u3,  v0 )).rg * wx.w;
        half2 r1 = uvTex.sample(linearS, float2(u0,  v12)).rg * wx.x
                 + uvTex.sample(linearS, float2(u12, v12)).rg * wx12
                 + uvTex.sample(linearS, float2(u3,  v12)).rg * wx.w;
        half2 r2 = uvTex.sample(linearS, float2(u0,  v3 )).rg * wx.x
                 + uvTex.sample(linearS, float2(u12, v3 )).rg * wx12
                 + uvTex.sample(linearS, float2(u3,  v3 )).rg * wx.w;
        uv = clamp(r0 * wy.x + r1 * wy12 + r2 * wy.w, half(0.0), half(1.0));
    } else {
        uv = uvTex.sample(linearS, coord).rg;
    }

    return ycbcrToRGBHalf(yVal, uv.x, uv.y, rangeMode, matrixMode);
}

inline half3 decodeBGRAPixel(texture2d<half, access::sample> tex,
                             int sx,
                             int sy,
                             int maxX,
                             int maxY) {
    half3 c = tex.read(uint2(uint(sx), uint(sy))).rgb;
    if (FC_COMPOSITE_MODE == 0u) {
        return c;
    }

    const half3 lumaW = half3(0.2126, 0.7152, 0.0722);
    half3 cL = tex.read(uint2(uint(max(sx - 1, 0)), uint(sy))).rgb;
    half3 cR = tex.read(uint2(uint(min(sx + 1, maxX)), uint(sy))).rgb;
    half3 cU = tex.read(uint2(uint(sx), uint(max(sy - 1, 0)))).rgb;
    half3 cD = tex.read(uint2(uint(sx), uint(min(sy + 1, maxY)))).rgb;

    half yC = dot(c, lumaW);
    half yAvg = half(0.25) * (dot(cL, lumaW) + dot(cR, lumaW) + dot(cU, lumaW) + dot(cD, lumaW));
    half ySharp = compositeSharpLumaHalf(yC, yAvg);

    half3 chromaC = c - yC;
    half3 chromaL = cL - dot(cL, lumaW);
    half3 chromaR = cR - dot(cR, lumaW);
    half3 chromaSmooth;
    if (FC_COMPOSITE_MODE == 2u) {
        half3 cL2 = tex.read(uint2(uint(max(sx - 2, 0)), uint(sy))).rgb;
        half3 cR2 = tex.read(uint2(uint(min(sx + 2, maxX)), uint(sy))).rgb;
        half3 chromaL2 = cL2 - dot(cL2, lumaW);
        half3 chromaR2 = cR2 - dot(cR2, lumaW);
        chromaSmooth = half(0.15) * chromaL2 + half(0.20) * chromaL + half(0.30) * chromaC + half(0.20) * chromaR + half(0.15) * chromaR2;
    } else {
        chromaSmooth = half(0.25) * chromaL + half(0.50) * chromaC + half(0.25) * chromaR;
    }
    return clamp(chromaSmooth + ySharp, half(0.0), half(1.0));
}

fragment half4 fragmentUnpackYUY2(VertexOut in [[stage_in]],
                                  texture2d<half, access::sample> packedTex [[texture(0)]],
                                  constant RenderUniforms &u [[buffer(0)]]) {
    int maxX = max(int(u.videoWidth) - 1, 0);
    int maxY = max(int(u.videoHeight) - 1, 0);
    float invW = 1.0 / max(float(u.videoWidth), 1.0);
    float invH = 1.0 / max(float(u.videoHeight), 1.0);
    int sx = clamp(int(floor(in.texCoord.x * float(u.videoWidth))), 0, maxX);
    int sy = clamp(int(floor(in.texCoord.y * float(u.videoHeight))), 0, maxY);
    uint32_t rangeMode = u.ycbcrRangeMode;
    uint32_t matrix = u.ycbcrMatrixMode;

    if (FC_DEINTERLACE_MODE == 2u) {
        int evenY = min((sy & ~1), maxY);
        return half4(decodePacked422Pixel(packedTex, sx, evenY, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, false), half(1.0));
    } else if (FC_DEINTERLACE_MODE == 1u) {
        half3 c0 = decodePacked422Pixel(packedTex, sx, max(sy - 1, 0), maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, false);
        half3 c1 = decodePacked422Pixel(packedTex, sx, sy, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, false);
        half3 c2 = decodePacked422Pixel(packedTex, sx, min(sy + 1, maxY), maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, false);
        return half4(half(0.25) * c0 + half(0.5) * c1 + half(0.25) * c2, half(1.0));
    }
    return half4(decodePacked422Pixel(packedTex, sx, sy, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, false), half(1.0));
}

fragment half4 fragmentUnpackUYVY(VertexOut in [[stage_in]],
                                  texture2d<half, access::sample> packedTex [[texture(0)]],
                                  constant RenderUniforms &u [[buffer(0)]]) {
    int maxX = max(int(u.videoWidth) - 1, 0);
    int maxY = max(int(u.videoHeight) - 1, 0);
    float invW = 1.0 / max(float(u.videoWidth), 1.0);
    float invH = 1.0 / max(float(u.videoHeight), 1.0);
    int sx = clamp(int(floor(in.texCoord.x * float(u.videoWidth))), 0, maxX);
    int sy = clamp(int(floor(in.texCoord.y * float(u.videoHeight))), 0, maxY);
    uint32_t rangeMode = u.ycbcrRangeMode;
    uint32_t matrix = u.ycbcrMatrixMode;

    if (FC_DEINTERLACE_MODE == 2u) {
        int evenY = min((sy & ~1), maxY);
        return half4(decodePacked422Pixel(packedTex, sx, evenY, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, true), half(1.0));
    } else if (FC_DEINTERLACE_MODE == 1u) {
        half3 c0 = decodePacked422Pixel(packedTex, sx, max(sy - 1, 0), maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, true);
        half3 c1 = decodePacked422Pixel(packedTex, sx, sy, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, true);
        half3 c2 = decodePacked422Pixel(packedTex, sx, min(sy + 1, maxY), maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, true);
        return half4(half(0.25) * c0 + half(0.5) * c1 + half(0.25) * c2, half(1.0));
    }
    return half4(decodePacked422Pixel(packedTex, sx, sy, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix, true), half(1.0));
}

fragment half4 fragmentUnpackNV12(VertexOut in [[stage_in]],
                                  texture2d<half, access::sample> yTex [[texture(0)]],
                                  texture2d<half, access::sample> uvTex [[texture(1)]],
                                  constant RenderUniforms &u [[buffer(0)]]) {
    int maxX = max(int(u.videoWidth) - 1, 0);
    int maxY = max(int(u.videoHeight) - 1, 0);
    float invW = 1.0 / max(float(u.videoWidth), 1.0);
    float invH = 1.0 / max(float(u.videoHeight), 1.0);
    int sx = clamp(int(floor(in.texCoord.x * float(u.videoWidth))), 0, maxX);
    int sy = clamp(int(floor(in.texCoord.y * float(u.videoHeight))), 0, maxY);
    uint32_t rangeMode = u.ycbcrRangeMode;
    uint32_t matrix = u.ycbcrMatrixMode;

    if (FC_DEINTERLACE_MODE == 2u) {
        int evenY = min((sy & ~1), maxY);
        return half4(decodeNV12Pixel(yTex, uvTex, sx, evenY, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix), half(1.0));
    } else if (FC_DEINTERLACE_MODE == 1u) {
        half3 c0 = decodeNV12Pixel(yTex, uvTex, sx, max(sy - 1, 0), maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix);
        half3 c1 = decodeNV12Pixel(yTex, uvTex, sx, sy, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix);
        half3 c2 = decodeNV12Pixel(yTex, uvTex, sx, min(sy + 1, maxY), maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix);
        return half4(half(0.25) * c0 + half(0.5) * c1 + half(0.25) * c2, half(1.0));
    }
    return half4(decodeNV12Pixel(yTex, uvTex, sx, sy, maxX, maxY, invW, invH, u.chromaOffset, rangeMode, matrix), half(1.0));
}

fragment half4 fragmentUnpackBGRA(VertexOut in [[stage_in]],
                                  texture2d<half, access::sample> tex [[texture(0)]],
                                  constant RenderUniforms &u [[buffer(0)]]) {
    int maxX = max(int(u.videoWidth) - 1, 0);
    int maxY = max(int(u.videoHeight) - 1, 0);
    int sx = clamp(int(floor(in.texCoord.x * float(u.videoWidth))), 0, maxX);
    int sy = clamp(int(floor(in.texCoord.y * float(u.videoHeight))), 0, maxY);

    if (FC_DEINTERLACE_MODE == 2u) {
        int evenY = min((sy & ~1), maxY);
        return half4(decodeBGRAPixel(tex, sx, evenY, maxX, maxY), half(1.0));
    } else if (FC_DEINTERLACE_MODE == 1u) {
        half3 c0 = decodeBGRAPixel(tex, sx, max(sy - 1, 0), maxX, maxY);
        half3 c1 = decodeBGRAPixel(tex, sx, sy, maxX, maxY);
        half3 c2 = decodeBGRAPixel(tex, sx, min(sy + 1, maxY), maxX, maxY);
        return half4(half(0.25) * c0 + half(0.5) * c1 + half(0.25) * c2, half(1.0));
    }
    return half4(decodeBGRAPixel(tex, sx, sy, maxX, maxY), half(1.0));
}

// MARK: - Stage B: Display-Resolution Upscale, Effects, Color Space & CRT Optics

inline half4 catmullRomWeightsHalf(half f) {
    half f2 = f * f;
    half f3 = f2 * f;
    return half4(
        half(-0.5) * f + f2 - half(0.5) * f3,
        half(1.0) - half(2.5) * f2 + half(1.5) * f3,
        half(0.5) * f + half(2.0) * f2 - half(1.5) * f3,
        half(-0.5) * f2 + half(0.5) * f3
    );
}

inline half3 sampleRGBBicubicHalf(texture2d<half, access::sample> tex,
                                  float2 coord,
                                  uint32_t videoWidth,
                                  uint32_t videoHeight,
                                  float2 uvOrigin,
                                  float2 uvSize) {
    // 9-tap hardware-bilinear Catmull-Rom (44% fewer fetches than 4x4 discrete reads).
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float w = max(float(videoWidth), 1.0);
    float h = max(float(videoHeight), 1.0);
    float invW = 1.0 / w;
    float invH = 1.0 / h;
    float2 halfTexel = float2(0.5 * invW, 0.5 * invH);
    float2 uvMin = uvOrigin + halfTexel;
    float2 uvMax = max(uvMin, uvOrigin + uvSize - halfTexel);

    float px = coord.x * w - 0.5;
    float py = coord.y * h - 0.5;
    float ix = floor(px);
    float iy = floor(py);
    half4 wx = catmullRomWeightsHalf(half(px - ix));
    half4 wy = catmullRomWeightsHalf(half(py - iy));

    half wx12 = wx.y + wx.z;
    half wy12 = wy.y + wy.z;
    float u0 = clamp((ix - 0.5) * invW, uvMin.x, uvMax.x);
    float u12 = clamp((ix + 0.5 + float(wx.z / wx12)) * invW, uvMin.x, uvMax.x);
    float u3 = clamp((ix + 2.5) * invW, uvMin.x, uvMax.x);
    float v0 = clamp((iy - 0.5) * invH, uvMin.y, uvMax.y);
    float v12 = clamp((iy + 0.5 + float(wy.z / wy12)) * invH, uvMin.y, uvMax.y);
    float v3 = clamp((iy + 2.5) * invH, uvMin.y, uvMax.y);

    half3 r0 = tex.sample(linearS, float2(u0,  v0 )).rgb * wx.x
             + tex.sample(linearS, float2(u12, v0 )).rgb * wx12
             + tex.sample(linearS, float2(u3,  v0 )).rgb * wx.w;
    half3 r1 = tex.sample(linearS, float2(u0,  v12)).rgb * wx.x
             + tex.sample(linearS, float2(u12, v12)).rgb * wx12
             + tex.sample(linearS, float2(u3,  v12)).rgb * wx.w;
    half3 r2 = tex.sample(linearS, float2(u0,  v3 )).rgb * wx.x
             + tex.sample(linearS, float2(u12, v3 )).rgb * wx12
             + tex.sample(linearS, float2(u3,  v3 )).rgb * wx.w;

    return max(r0 * wy.x + r1 * wy12 + r2 * wy.w, half(0.0));
}

inline half2 sampleChromaBicubicHalf(texture2d<half, access::sample> tex,
                                     float2 coord,
                                     float2 uvOrigin,
                                     float2 uvSize) {
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float w = max(float(tex.get_width()), 1.0);
    float h = max(float(tex.get_height()), 1.0);
    float invW = 1.0 / w;
    float invH = 1.0 / h;
    float2 halfTexel = float2(0.5 * invW, 0.5 * invH);
    float2 uvMin = uvOrigin + halfTexel;
    float2 uvMax = max(uvMin, uvOrigin + uvSize - halfTexel);

    float px = coord.x * w - 0.5;
    float py = coord.y * h - 0.5;
    float ix = floor(px);
    float iy = floor(py);
    half4 wx = catmullRomWeightsHalf(half(px - ix));
    half4 wy = catmullRomWeightsHalf(half(py - iy));

    half wx12 = wx.y + wx.z;
    half wy12 = wy.y + wy.z;
    float u0 = clamp((ix - 0.5) * invW, uvMin.x, uvMax.x);
    float u12 = clamp((ix + 0.5 + float(wx.z / wx12)) * invW, uvMin.x, uvMax.x);
    float u3 = clamp((ix + 2.5) * invW, uvMin.x, uvMax.x);
    float v0 = clamp((iy - 0.5) * invH, uvMin.y, uvMax.y);
    float v12 = clamp((iy + 0.5 + float(wy.z / wy12)) * invH, uvMin.y, uvMax.y);
    float v3 = clamp((iy + 2.5) * invH, uvMin.y, uvMax.y);

    half2 r0 = tex.sample(linearS, float2(u0,  v0 )).rg * wx.x
             + tex.sample(linearS, float2(u12, v0 )).rg * wx12
             + tex.sample(linearS, float2(u3,  v0 )).rg * wx.w;
    half2 r1 = tex.sample(linearS, float2(u0,  v12)).rg * wx.x
             + tex.sample(linearS, float2(u12, v12)).rg * wx12
             + tex.sample(linearS, float2(u3,  v12)).rg * wx.w;
    half2 r2 = tex.sample(linearS, float2(u0,  v3 )).rg * wx.x
             + tex.sample(linearS, float2(u12, v3 )).rg * wx12
             + tex.sample(linearS, float2(u3,  v3 )).rg * wx.w;

    return clamp(r0 * wy.x + r1 * wy12 + r2 * wy.w, half(0.0), half(1.0));
}

inline half applyContrastAdaptiveSharpenLumaHalf(half yC,
                                                 half yN,
                                                 half yS,
                                                 half yW,
                                                 half yE,
                                                 half sharpness) {
    half yMin = min(yC, min(min(yN, yS), min(yW, yE)));
    half yMax = max(yC, max(max(yN, yS), max(yW, yE)));
    half headroom = sqrt(clamp(min(yMin, half(1.0) - yMax) / max(yMax, half(1e-4)), half(0.0), half(1.0)));
    half gain = sharpness * half(0.90) * headroom;
    half yAvg = half(0.25) * (yN + yS + yW + yE);
    half sharpened = yC + (yC - yAvg) * gain;
    return clamp(sharpened, max(half(0.0), yMin - half(0.04)), min(max(half(1.0), yMax), yMax + half(0.04)));
}

inline half3 applyContrastAdaptiveSharpenRGBHalf(texture2d<half, access::sample> tex,
                                                 half3 rgbC,
                                                 float2 coord,
                                                 float2 uvMin,
                                                 float2 uvMax,
                                                 float2 invTexSize,
                                                 half sharpness) {
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    const half3 lumaW = half3(0.2126, 0.7152, 0.0722);
    half yC = dot(rgbC, lumaW);
    half yN = dot(tex.sample(linearS, clamp(coord + float2(0.0, -invTexSize.y), uvMin, uvMax)).rgb, lumaW);
    half yS = dot(tex.sample(linearS, clamp(coord + float2(0.0,  invTexSize.y), uvMin, uvMax)).rgb, lumaW);
    half yW = dot(tex.sample(linearS, clamp(coord + float2(-invTexSize.x, 0.0), uvMin, uvMax)).rgb, lumaW);
    half yE = dot(tex.sample(linearS, clamp(coord + float2( invTexSize.x, 0.0), uvMin, uvMax)).rgb, lumaW);
    half yOut = applyContrastAdaptiveSharpenLumaHalf(yC, yN, yS, yW, yE, sharpness);
    half upper = max(half(1.0), max(rgbC.r, max(rgbC.g, rgbC.b)));
    return clamp(rgbC + (yOut - yC), half(0.0), upper);
}

inline half3 applyEffectsHalf(half3 color,
                              float2 texCoord,
                              constant RenderUniforms &uniforms,
                              texture3d<half, access::sample> lutTex) {
    if (!FC_HAS_EFFECTS) {
        return color;
    }

    uint32_t flags = uniforms.effectFlags;
    half3 outColor = color;

    // 0. Picture Adjustments (Brightness, Contrast, Gamma, Saturation)
    if ((flags & 64u) != 0u) {
        half con = half(clamp(uniforms.pictureContrast, 0.25, 2.0));
        outColor = clamp((outColor - half(0.5)) * con + half(0.5) + half(uniforms.pictureBrightness), half(0.0), half(1.0));
        float g = clamp(uniforms.pictureGamma, 0.4, 2.5);
        if (abs(g - 1.0) > 0.001) {
            outColor = pow(max(outColor, half(0.0)), half3(half(1.0 / g)));
        }
        half sat = half(clamp(uniforms.pictureSaturation, 0.0, 2.0));
        if (abs(float(sat) - 1.0) > 0.001) {
            half luma = dot(outColor, half3(0.2126, 0.7152, 0.0722));
            outColor = clamp(mix(half3(luma), outColor, sat), half(0.0), half(1.0));
        }
    }

    // 1. Open standard .cube 3D LUT (honors DOMAIN_MIN / DOMAIN_MAX)
    if ((flags & 32u) != 0u && uniforms.lutSize >= 2.0 && uniforms.cubeIntensity > 0.001) {
        constexpr sampler lutS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float scale = (uniforms.lutSize - 1.0) / uniforms.lutSize;
        float offset = 0.5 / uniforms.lutSize;
        float3 domainMin = float3(uniforms.lutDomainMinR, uniforms.lutDomainMinG, uniforms.lutDomainMinB);
        float3 domainInvRange = float3(uniforms.lutDomainInvRangeR, uniforms.lutDomainInvRangeG, uniforms.lutDomainInvRangeB);
        float3 normCol = (float3(outColor) - domainMin) * domainInvRange;
        float3 lutCoord = clamp(normCol, 0.0, 1.0) * scale + offset;
        half3 graded = lutTex.sample(lutS, lutCoord).rgb;
        outColor = mix(outColor, graded, half(clamp(uniforms.cubeIntensity, 0.0, 1.0)));
    }

    // 2. Vivid (saturation + contrast)
    if ((flags & 16u) != 0u && uniforms.vividIntensity > 0.001) {
        half satAmt = half(clamp(uniforms.vividIntensity, 0.0, 1.0));
        half conAmt = half(clamp(uniforms.vividContrast, 0.0, 1.0));
        half luma = dot(outColor, half3(0.2126, 0.7152, 0.0722));
        half3 sat = mix(half3(luma), outColor, half(1.0) + half(0.45) * satAmt);
        outColor = clamp((sat - half(0.5)) * (half(1.0) + half(0.30) * conAmt) + half(0.5), half(0.0), half(1.0));
    }

    // 3. Monochrome (Neutral -> Green P1 -> Amber P3 phosphor tint)
    if ((flags & 8u) != 0u && uniforms.monochromeIntensity > 0.001) {
        half luma = dot(outColor, half3(0.299, 0.587, 0.114));
        half t = half(clamp(uniforms.monochromeTint, 0.0, 1.0));
        half3 neutralTone = half3(1.0, 1.0, 1.0);
        half3 greenP1 = half3(0.32, 1.0, 0.45);
        half3 amberP3 = half3(1.0, 0.68, 0.18);
        half3 tintColor = (t < half(0.5))
            ? mix(neutralTone, greenP1, t * half(2.0))
            : mix(greenP1, amberP3, (t - half(0.5)) * half(2.0));
        outColor = mix(outColor, luma * tintColor, half(clamp(uniforms.monochromeIntensity, 0.0, 1.0)));
    }

    // 4. Handheld LCD Grid (computed in source coordinates so rotation and cropping stay pixel-locked)
    if ((flags & 4u) != 0u && uniforms.lcdGridIntensity > 0.001) {
        bool swapsAxes = FC_HAS_TRANSFORM && ((uniforms.transformFlags & 1u) != 0u);
        float quadW = max(float(max(uniforms.targetWidth, 2u)) * uniforms.scale.x, 2.0);
        float quadH = max(float(max(uniforms.targetHeight, 2u)) * uniforms.scale.y, 2.0);
        float outAlongSrcX = swapsAxes ? quadH : quadW;
        float outAlongSrcY = swapsAxes ? quadW : quadH;
        float visSrcW = max(float(uniforms.videoWidth) * uniforms.uvSize.x, 1.0);
        float visSrcH = max(float(uniforms.videoHeight) * uniforms.uvSize.y, 1.0);
        float normSrcX = (texCoord.x - uniforms.uvOrigin.x) / max(uniforms.uvSize.x, 1e-4);
        float normSrcY = (texCoord.y - uniforms.uvOrigin.y) / max(uniforms.uvSize.y, 1e-4);
        half gx = half((visSrcW * 2.0 <= outAlongSrcX)
            ? (0.5 + 0.5 * sin(texCoord.x * float(uniforms.videoWidth) * 6.2831853))
            : (0.5 + 0.5 * sin(normSrcX * outAlongSrcX * 3.14159265)));
        half gy = half((visSrcH * 2.0 <= outAlongSrcY)
            ? (0.5 + 0.5 * sin(texCoord.y * float(uniforms.videoHeight) * 6.2831853))
            : (0.5 + 0.5 * sin(normSrcY * outAlongSrcY * 3.14159265)));
        half grid = mix(half(1.0), half(0.65) + half(0.35) * min(gx, gy), half(clamp(uniforms.lcdGridIntensity, 0.0, 1.0)));
        outColor = clamp(outColor * grid, half(0.0), half(1.0));
    }

    return clamp(outColor, half(0.0), half(1.0));
}

// HDR SDR-referred effects pass in Rec.709 primaries (float3, sign-preserving so negative
// out-of-gamut BT.2020/P3 coordinates and highlights > 203 nits round-trip intact).
inline float3 applyEffectsHDRFloat(float3 color,
                                   float2 texCoord,
                                   constant RenderUniforms &uniforms,
                                   texture3d<half, access::sample> lutTex) {
    uint32_t flags = uniforms.effectFlags;
    float3 outColor = color;

    // 0. Picture Adjustments (identity guarded so default 0,1,1,1 is an exact no-op)
    if ((flags & 64u) != 0u) {
        float con = clamp(uniforms.pictureContrast, 0.25, 2.0);
        float bri = uniforms.pictureBrightness;
        if (abs(con - 1.0) > 0.0001 || abs(bri) > 0.0001) {
            outColor = max((outColor - 0.5) * con + 0.5 + bri, min(outColor, 0.0));
        }
        float g = clamp(uniforms.pictureGamma, 0.4, 2.5);
        if (abs(g - 1.0) > 0.001) {
            float3 absCol = abs(outColor);
            float3 mag = select(pow(max(absCol, 1e-12), float3(1.0 / g)), float3(0.0), absCol <= 1e-12);
            outColor = select(-mag, mag, outColor >= 0.0);
        }
        float sat = clamp(uniforms.pictureSaturation, 0.0, 2.0);
        if (abs(sat - 1.0) > 0.001) {
            float luma = max(dot(outColor, float3(0.2126, 0.7152, 0.0722)), 0.0);
            outColor = max(mix(float3(luma), outColor, sat), min(outColor, 0.0));
        }
    }

    // 1. Open standard .cube 3D LUT (preserves signed out-of-gamut residual & highlights above domain max)
    if ((flags & 32u) != 0u && uniforms.lutSize >= 2.0 && uniforms.cubeIntensity > 0.001) {
        constexpr sampler lutS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float scale = (uniforms.lutSize - 1.0) / uniforms.lutSize;
        float offset = 0.5 / uniforms.lutSize;
        float3 domainMin = float3(uniforms.lutDomainMinR, uniforms.lutDomainMinG, uniforms.lutDomainMinB);
        float3 domainInvRange = float3(uniforms.lutDomainInvRangeR, uniforms.lutDomainInvRangeG, uniforms.lutDomainInvRangeB);
        float3 negResidual = min(outColor - domainMin, 0.0);
        float3 clampedIn = outColor - negResidual;
        float3 normCol = (clampedIn - domainMin) * domainInvRange;
        float headroomScale = max(max3(normCol.r, normCol.g, normCol.b), 1.0);
        float3 lutCoord = clamp(normCol / headroomScale, 0.0, 1.0) * scale + offset;
        float3 graded = float3(lutTex.sample(lutS, lutCoord).rgb);
        if (headroomScale > 1.0) {
            graded = domainMin + (graded - domainMin) * headroomScale;
        }
        graded += negResidual;
        outColor = mix(outColor, graded, clamp(uniforms.cubeIntensity, 0.0, 1.0));
    }

    // 2. Vivid (saturation + contrast, sign-preserving & unclamped highlights)
    if ((flags & 16u) != 0u && uniforms.vividIntensity > 0.001) {
        float satAmt = clamp(uniforms.vividIntensity, 0.0, 1.0);
        float conAmt = clamp(uniforms.vividContrast, 0.0, 1.0);
        float3 floorBound = min(outColor, 0.0);
        float luma = max(dot(outColor, float3(0.2126, 0.7152, 0.0722)), 0.0);
        float3 sat = mix(float3(luma), outColor, 1.0 + 0.45 * satAmt);
        outColor = max((sat - 0.5) * (1.0 + 0.30 * conAmt) + 0.5, floorBound);
    }

    // 3. Monochrome (Neutral -> Green P1 -> Amber P3 phosphor tint)
    if ((flags & 8u) != 0u && uniforms.monochromeIntensity > 0.001) {
        float luma = max(dot(outColor, float3(0.299, 0.587, 0.114)), 0.0);
        float t = clamp(uniforms.monochromeTint, 0.0, 1.0);
        float3 neutralTone = float3(1.0, 1.0, 1.0);
        float3 greenP1 = float3(0.32, 1.0, 0.45);
        float3 amberP3 = float3(1.0, 0.68, 0.18);
        float3 tintColor = (t < 0.5)
            ? mix(neutralTone, greenP1, t * 2.0)
            : mix(greenP1, amberP3, (t - 0.5) * 2.0);
        outColor = mix(outColor, luma * tintColor, clamp(uniforms.monochromeIntensity, 0.0, 1.0));
    }

    // 4. Handheld LCD Grid
    if ((flags & 4u) != 0u && uniforms.lcdGridIntensity > 0.001) {
        bool swapsAxes = FC_HAS_TRANSFORM && ((uniforms.transformFlags & 1u) != 0u);
        float quadW = max(float(max(uniforms.targetWidth, 2u)) * uniforms.scale.x, 2.0);
        float quadH = max(float(max(uniforms.targetHeight, 2u)) * uniforms.scale.y, 2.0);
        float outAlongSrcX = swapsAxes ? quadH : quadW;
        float outAlongSrcY = swapsAxes ? quadW : quadH;
        float visSrcW = max(float(uniforms.videoWidth) * uniforms.uvSize.x, 1.0);
        float visSrcH = max(float(uniforms.videoHeight) * uniforms.uvSize.y, 1.0);
        float normSrcX = (texCoord.x - uniforms.uvOrigin.x) / max(uniforms.uvSize.x, 1e-4);
        float normSrcY = (texCoord.y - uniforms.uvOrigin.y) / max(uniforms.uvSize.y, 1e-4);
        float gx = (visSrcW * 2.0 <= outAlongSrcX)
            ? (0.5 + 0.5 * sin(texCoord.x * float(uniforms.videoWidth) * 6.2831853))
            : (0.5 + 0.5 * sin(normSrcX * outAlongSrcX * 3.14159265));
        float gy = (visSrcH * 2.0 <= outAlongSrcY)
            ? (0.5 + 0.5 * sin(texCoord.y * float(uniforms.videoHeight) * 6.2831853))
            : (0.5 + 0.5 * sin(normSrcY * outAlongSrcY * 3.14159265));
        float grid = mix(1.0, 0.65 + 0.35 * min(gx, gy), clamp(uniforms.lcdGridIntensity, 0.0, 1.0));
        outColor = outColor * grid;
    }

    return outColor;
}

inline half3 applyEffectsAndFinalizeColorSpaceHalf(half3 signalRGB,
                                                   float2 texCoord,
                                                   constant RenderUniforms &u,
                                                   texture3d<half, access::sample> lutTex) {
    if (!FC_HAS_EFFECTS) {
        return finalizeColorSpaceHalf(signalRGB, u);
    }
    if (!FC_HAS_COLOR_CONV || u.transferMode == 0u) {
        return finalizeColorSpaceHalf(applyEffectsHalf(signalRGB, texCoord, u, lutTex), u);
    }
    float3 linearRGB = (u.transferMode == 1u)
        ? pqToLinearEDR(float3(signalRGB))
        : hlgToLinearEDR(float3(signalRGB));
    // Run SDR-referred effects in Rec.709 primaries while preserving signed out-of-gamut coordinates.
    float3 linear709 = convertGamut(linearRGB, u.colorPrimariesMode, 0u);
    float3 sdrReferred = linearToSDRReferred(linear709);
    float3 graded = applyEffectsHDRFloat(sdrReferred, texCoord, u, lutTex);
    // Clamp before pow(..., 2.4) and in linear space so extreme adjustments never overflow or yield Inf.
    float3 gradedLinear709 = clamp(sdrReferredToLinear(clamp(graded, -20.0, 20.0)), -1000.0, 1000.0);
    return finalizeLinearColorSpaceHalf(gradedLinear709, 0u, u);
}

// Quarter-resolution optical faceplate halation prepass (runs at W/4 x H/4, ~0.04 ms on M1).
// Computes the two-ring phosphor scatter + color effects + linear-light energy once in source
// space so the 4.5K/5K display pass only needs 1 hardware-linear texture tap instead of 8 + 3x pow.
fragment half4 fragmentCRTHalation(VertexOut in [[stage_in]],
                                   texture2d<half, access::sample> srcTex [[texture(0)]],
                                   texture3d<half, access::sample> lutTex [[texture(2)]],
                                   constant RenderUniforms &uniforms [[buffer(0)]]) {
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = in.texCoord;
    float2 r1 = float2(2.4 / max(float(uniforms.videoWidth), 1.0), 2.4 / max(float(uniforms.videoHeight), 1.0));
    float2 r2 = float2(6.5 / max(float(uniforms.videoWidth), 1.0), 6.5 / max(float(uniforms.videoHeight), 1.0));

    half3 inner = half(0.25) * (
        srcTex.sample(linearS, uv + float2(-r1.x, -r1.y)).rgb +
        srcTex.sample(linearS, uv + float2( r1.x, -r1.y)).rgb +
        srcTex.sample(linearS, uv + float2(-r1.x,  r1.y)).rgb +
        srcTex.sample(linearS, uv + float2( r1.x,  r1.y)).rgb
    );
    half3 outer = half(0.25) * (
        srcTex.sample(linearS, uv + float2( r2.x,  0.0)).rgb +
        srcTex.sample(linearS, uv + float2(-r2.x,  0.0)).rgb +
        srcTex.sample(linearS, uv + float2( 0.0,  r2.y)).rgb +
        srcTex.sample(linearS, uv + float2( 0.0, -r2.y)).rgb
    );
    half3 halationSignal = half(0.62) * inner + half(0.38) * outer;
    half3 gradedHalo = applyEffectsAndFinalizeColorSpaceHalf(halationSignal, uv, uniforms, lutTex);
    bool isLinearHDR = FC_HAS_COLOR_CONV && (uniforms.outputMode >= 2u);
    half3 haloLin = isLinearHDR ? max(gradedHalo, half(0.0)) : srgbToLinearHalf(clamp(gradedHalo, half(0.0), half(1.0)));
    half pGlow = half(clamp(uniforms.phosphorGlow, 0.0, 1.0));
    half3 warmGlassTint = half3(1.06, 0.95, 0.84);
    half3 haloEnergy = max(haloLin - half(0.10), half(0.0)) * pGlow * warmGlassTint;
    return half4(haloEnergy, half(1.0));
}

// Physical linear-light CRT model: electron beam focus/bloom, aperture grille + slot mask,
// multi-radius optical faceplate halation, P22 phosphor colorimetry, and energized raster timing.
// SFU-optimized for Apple Silicon: merged EOTF pow, rational highlight shoulder, ALU slot/grain.
inline half3 applyCRTOpticsHalf(half3 displayRGB,
                                half3 precomputedHaloEnergy,
                                float2 outputUV,
                                float2 sourceUV,
                                constant RenderUniforms &u) {
    if (!FC_CRT_SCANLINES && !FC_CRT_PHOSPHOR) {
        return displayRGB;
    }

    uint32_t flags = u.effectFlags;
    bool isLinearHDR = FC_HAS_COLOR_CONV && (u.outputMode >= 2u);

    half pInt = FC_CRT_PHOSPHOR ? half(clamp(u.phosphorIntensity, 0.0, 1.0)) : half(0.0);
    half pGlow = FC_CRT_PHOSPHOR ? half(clamp(u.phosphorGlow, 0.0, 1.0)) : half(0.0);
    half sInt = FC_CRT_SCANLINES ? half(clamp(u.scanlineIntensity, 0.0, 1.0)) : half(0.0);
    half sWeight = FC_CRT_SCANLINES ? half(clamp(u.scanlineWeight, 0.0, 1.0)) : half(0.0);
    half crtStrength = max(sInt, pInt);
    float eotfGammaF = 1.0 + 0.10 * float(crtStrength);
    half eotfGamma = half(eotfGammaF);

    // Merge sRGB->linear (gamma 2.4) and CRT EOTF (1.0 + 0.10*crtStrength) continuously across
    // the sRGB threshold so dark shades below 0.04045 stay strictly monotonic.
    half3 linearCol;
    if (isLinearHDR) {
        linearCol = pow(max(displayRGB, half(0.0)), half3(eotfGamma));
    } else {
        float3 c = clamp(float3(displayRGB), 0.0, 1.0);
        // Choosing base and exponent first needs one pow instead of two, with the same result.
        bool3 isLow = c <= 0.04045;
        float3 base = select((c + 0.055) * (1.0 / 1.055), c * (1.0 / 12.92), isLow);
        float3 exponent = select(float3(2.4 * eotfGammaF), float3(eotfGammaF), isLow);
        linearCol = half3(pow(base, exponent));
    }

    if (!FC_HAS_EFFECTS || (flags & 8u) == 0u || u.monochromeIntensity < 0.05) {
        linearCol *= mix(half3(1.0), half3(1.03, 1.00, 0.96), crtStrength);
    }

    half3 glassFaceplateScatter = half3(0.0);
    if (FC_CRT_PHOSPHOR && pGlow > half(0.001)) {
        linearCol += precomputedHaloEnergy * half(0.44);
        linearCol *= (half(1.0) + pGlow * half(0.14));
        glassFaceplateScatter = precomputedHaloEnergy * half(0.16);
    }

    // Compute scanline and phosphor grille geometry in source coordinates so 90°/270° TATE
    // rotation and anamorphic/overscan cropping stay aligned with the source's scanlines.
    bool swapsAxes = FC_HAS_TRANSFORM && ((u.transformFlags & 1u) != 0u);
    float quadW = max(float(max(u.targetWidth, 12u)) * u.scale.x, 2.0);
    float quadH = max(float(max(u.targetHeight, 2u)) * u.scale.y, 2.0);
    float outAlongSrcX = swapsAxes ? quadH : quadW;
    float outAlongSrcY = swapsAxes ? quadW : quadH;
    float visSrcW = max(float(u.videoWidth) * u.uvSize.x, 1.0);
    float visSrcH = max(float(u.videoHeight) * u.uvSize.y, 1.0);

    float scanLines;
    if (visSrcH <= 480.0 && outAlongSrcY >= visSrcH * 2.0) {
        scanLines = float(u.videoHeight);
    } else if (visSrcH <= 480.0) {
        scanLines = (outAlongSrcY * 0.5) / max(u.uvSize.y, 1e-4);
    } else {
        scanLines = clamp(round(outAlongSrcY / 4.0), 224.0, 360.0) / max(u.uvSize.y, 1e-4);
    }

    if (FC_CRT_SCANLINES && sInt > half(0.001)) {
        half distFromCenter = half(fract(sourceUV.y * scanLines + 0.25) - 0.5);
        half sigmaDark = mix(half(0.28), half(0.16), sWeight);
        half sigmaBright = mix(half(0.56), half(0.42), sWeight);
        half3 chEnergy = sqrt(clamp(linearCol, half(0.0), half(1.0)));
        half3 sigma = mix(half3(sigmaDark), half3(sigmaBright), chEnergy);
        half3 beam = exp(-(distFromCenter * distFromCenter) / (half(2.0) * sigma * sigma));
        half peakBoost = mix(half(1.24), half(1.56), sWeight);
        linearCol *= mix(half3(1.0), beam * peakBoost, sInt);
    }

    if (FC_CRT_PHOSPHOR && pInt > half(0.001)) {
        float visibleGrilleCycles = min(visSrcW * 0.5, max(round(outAlongSrcX / 5.5), 4.0));
        float grilleCycles = visibleGrilleCycles / max(u.uvSize.x, 1e-4);
        half px = half(fract(sourceUV.x * grilleCycles) * 3.0);
        half3 centers = half3(0.5, 1.5, 2.5);
        half3 delta = abs(half3(px) - centers);
        half3 wrapped = min(delta, half(3.0) - delta);
        half3 triad = exp(-wrapped * wrapped * half(2.1));

        // Branchless ALU slot-mask bridge (replaces fmod + sin SFU ops)
        float colHalf = fract(floor(sourceUV.x * grilleCycles) * 0.5);
        half slotWave = half(abs(fract(sourceUV.y * scanLines + colHalf) * 2.0 - 1.0));
        half slotBridge = half(0.89) + half(0.11) * (half(1.0) - slotWave * slotWave);

        half3 maskGain = (half(0.30) + half(1.18) * triad) * slotBridge;
        linearCol *= mix(half3(1.0), maskGain, pInt);
    }

    if (u.timeSeconds > 0.0001) {
        // Pure ALU raster hum + micro-scintillation (zero sin() SFU stalls at 4.5K/5K)
        half humWave = half(fract(sourceUV.y - u.timeSeconds * 0.716) * 2.0 - 1.0);
        half hum = half(1.0) + half(0.014) * crtStrength * (half(1.0) - half(2.0) * humWave * humWave);
        uint2 pxCoord = uint2(floor(outputUV * float2(float(max(u.targetWidth, 1u)), float(max(u.targetHeight, 1u)))));
        uint h = (pxCoord.x * 1664525u) ^ (pxCoord.y * 1013904223u) ^ (uint(u.timeSeconds * 60.0) * 2654435761u);
        h ^= h >> 16;
        h *= 2246822519u;
        h ^= h >> 13;
        half grain = half(float(h & 0xFFFFu) * (1.0 / 65535.0));
        half flicker = half(1.0) + (grain - half(0.5)) * half(0.012) * pInt;
        linearCol *= hum * flicker;
    }

    linearCol += glassFaceplateScatter;

    half2 vUV = half2((outputUV - 0.5) * 2.0);
    half vignette = max(half(0.85), half(1.0) - half(0.05) * crtStrength * dot(vUV, vUV));
    linearCol *= vignette;

    if (isLinearHDR) {
        return max(linearCol, half(0.0));
    }

    // Smooth rational highlight shoulder (replaces 3x tanh SFU ops with pure FMA)
    half3 over = max(linearCol - half(0.88), half(0.0)) * half(1.0 / 0.45);
    half3 compressed = select(linearCol, half(0.88) + half(0.12) * (over / (half(1.0) + over)), linearCol > half(0.88));
    return linearToSRGBHalf(clamp(compressed, half(0.0), half(1.0)));
}

fragment half4 fragmentDisplayRGB(VertexOut in [[stage_in]],
                                  texture2d<half, access::sample> srcTex [[texture(0)]],
                                  texture2d<half, access::sample> halationTex [[texture(1)]],
                                  texture3d<half, access::sample> lutTex [[texture(2)]],
                                  constant RenderUniforms &uniforms [[buffer(0)]]) {
    float2 sampleUV = uniforms.uvOrigin + applyTransformUV(in.texCoord, uniforms.transformFlags) * uniforms.uvSize;
    uint32_t texW = max(srcTex.get_width(), 1u);
    uint32_t texH = max(srcTex.get_height(), 1u);
    float2 invTexSize = float2(1.0 / float(texW), 1.0 / float(texH));
    float2 halfTexel = 0.5 * invTexSize;
    float2 uvMin = uniforms.uvOrigin + halfTexel;
    float2 uvMax = max(uvMin, uniforms.uvOrigin + uniforms.uvSize - halfTexel);

    half3 rgb;
    if (FC_FILTER_MODE == 2u) {
        constexpr sampler nearestS(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
        rgb = srcTex.sample(nearestS, sampleUV).rgb;
    } else if (FC_FILTER_MODE == 1u) {
        constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        rgb = srcTex.sample(linearS, clamp(sampleUV, uvMin, uvMax)).rgb;
    } else {
        rgb = sampleRGBBicubicHalf(srcTex, sampleUV, texW, texH,
                                   uniforms.uvOrigin, uniforms.uvSize);
    }

    if (FC_HAS_SHARPNESS && uniforms.sharpness > 0.001) {
        rgb = applyContrastAdaptiveSharpenRGBHalf(srcTex, rgb, sampleUV, uvMin, uvMax, invTexSize, half(clamp(uniforms.sharpness, 0.0, 1.0)));
    }

    half3 halationEnergy = half3(0.0);
    if (FC_CRT_PHOSPHOR && uniforms.phosphorGlow > 0.001) {
        constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        halationEnergy = halationTex.sample(linearS, sampleUV).rgb;
    }

    half3 base = applyEffectsAndFinalizeColorSpaceHalf(rgb, sampleUV, uniforms, lutTex);
    return half4(encodeOutputHalf(applyCRTOpticsHalf(base, halationEnergy, in.texCoord, sampleUV, uniforms), uniforms), half(1.0));
}

// MARK: - Stage B (direct YUV): bi-planar Y/CbCr sampled without a Stage A RGB prepass

inline half sampleLumaBicubicHalf(texture2d<half, access::sample> tex,
                                  float2 coord,
                                  uint32_t videoWidth,
                                  uint32_t videoHeight,
                                  float2 uvOrigin,
                                  float2 uvSize) {
    // Same 9-tap hardware-bilinear Catmull-Rom as sampleRGBBicubicHalf, on the luma plane only.
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float w = max(float(videoWidth), 1.0);
    float h = max(float(videoHeight), 1.0);
    float invW = 1.0 / w;
    float invH = 1.0 / h;
    float2 halfTexel = float2(0.5 * invW, 0.5 * invH);
    float2 uvMin = uvOrigin + halfTexel;
    float2 uvMax = max(uvMin, uvOrigin + uvSize - halfTexel);

    float px = coord.x * w - 0.5;
    float py = coord.y * h - 0.5;
    float ix = floor(px);
    float iy = floor(py);
    half4 wx = catmullRomWeightsHalf(half(px - ix));
    half4 wy = catmullRomWeightsHalf(half(py - iy));

    half wx12 = wx.y + wx.z;
    half wy12 = wy.y + wy.z;
    float u0 = clamp((ix - 0.5) * invW, uvMin.x, uvMax.x);
    float u12 = clamp((ix + 0.5 + float(wx.z / wx12)) * invW, uvMin.x, uvMax.x);
    float u3 = clamp((ix + 2.5) * invW, uvMin.x, uvMax.x);
    float v0 = clamp((iy - 0.5) * invH, uvMin.y, uvMax.y);
    float v12 = clamp((iy + 0.5 + float(wy.z / wy12)) * invH, uvMin.y, uvMax.y);
    float v3 = clamp((iy + 2.5) * invH, uvMin.y, uvMax.y);

    half r0 = tex.sample(linearS, float2(u0,  v0 )).r * wx.x
            + tex.sample(linearS, float2(u12, v0 )).r * wx12
            + tex.sample(linearS, float2(u3,  v0 )).r * wx.w;
    half r1 = tex.sample(linearS, float2(u0,  v12)).r * wx.x
            + tex.sample(linearS, float2(u12, v12)).r * wx12
            + tex.sample(linearS, float2(u3,  v12)).r * wx.w;
    half r2 = tex.sample(linearS, float2(u0,  v3 )).r * wx.x
            + tex.sample(linearS, float2(u12, v3 )).r * wx12
            + tex.sample(linearS, float2(u3,  v3 )).r * wx.w;

    return clamp(r0 * wy.x + r1 * wy12 + r2 * wy.w, half(0.0), half(1.0));
}

fragment half4 fragmentDisplayNV12(VertexOut in [[stage_in]],
                                   texture2d<half, access::sample> yTex [[texture(0)]],
                                   texture2d<half, access::sample> halationTex [[texture(1)]],
                                   texture3d<half, access::sample> lutTex [[texture(2)]],
                                   texture2d<half, access::sample> uvTex [[texture(3)]],
                                   constant RenderUniforms &uniforms [[buffer(0)]]) {
    float2 sampleUV = uniforms.uvOrigin + applyTransformUV(in.texCoord, uniforms.transformFlags) * uniforms.uvSize;
    constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    half yVal;
    half2 cbcr;
    if (FC_FILTER_MODE == 2u) {
        // Pixel: nearest luma texel, chroma sampled at that texel's chroma site (matches decodeNV12Pixel).
        float w = max(float(uniforms.videoWidth), 1.0);
        float h = max(float(uniforms.videoHeight), 1.0);
        float2 texel = clamp(floor(sampleUV * float2(w, h)), float2(0.0), float2(w - 1.0, h - 1.0));
        float2 centre = (texel + 0.5) / float2(w, h);
        constexpr sampler nearestS(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
        yVal = yTex.sample(nearestS, centre).r;
        cbcr = uvTex.sample(linearS, centre + uniforms.chromaOffset).rg;
    } else if (FC_FILTER_MODE == 1u) {
        float2 halfTexel = float2(0.5 / max(float(uniforms.videoWidth), 1.0),
                                  0.5 / max(float(uniforms.videoHeight), 1.0));
        float2 uvMin = uniforms.uvOrigin + halfTexel;
        float2 uvMax = max(uvMin, uniforms.uvOrigin + uniforms.uvSize - halfTexel);
        float2 clampedUV = clamp(sampleUV, uvMin, uvMax);
        yVal = yTex.sample(linearS, clampedUV).r;
        float2 chromaHalfTexel = float2(0.5 / max(float(uvTex.get_width()), 1.0),
                                        0.5 / max(float(uvTex.get_height()), 1.0));
        float2 chromaMin = uniforms.uvOrigin + chromaHalfTexel;
        float2 chromaMax = max(chromaMin, uniforms.uvOrigin + uniforms.uvSize - chromaHalfTexel);
        cbcr = uvTex.sample(linearS, clamp(sampleUV + uniforms.chromaOffset, chromaMin, chromaMax)).rg;
    } else {
        yVal = sampleLumaBicubicHalf(yTex, sampleUV, uniforms.videoWidth, uniforms.videoHeight,
                                     uniforms.uvOrigin, uniforms.uvSize);
        cbcr = sampleChromaBicubicHalf(uvTex, sampleUV + uniforms.chromaOffset, uniforms.uvOrigin, uniforms.uvSize);
    }
    if (FC_HAS_SHARPNESS && uniforms.sharpness > 0.001) {
        float2 invLuma = float2(1.0 / max(float(uniforms.videoWidth), 1.0),
                                1.0 / max(float(uniforms.videoHeight), 1.0));
        float2 halfLuma = 0.5 * invLuma;
        float2 lumaMin = uniforms.uvOrigin + halfLuma;
        float2 lumaMax = max(lumaMin, uniforms.uvOrigin + uniforms.uvSize - halfLuma);
        half yN = yTex.sample(linearS, clamp(sampleUV + float2(0.0, -invLuma.y), lumaMin, lumaMax)).r;
        half yS = yTex.sample(linearS, clamp(sampleUV + float2(0.0,  invLuma.y), lumaMin, lumaMax)).r;
        half yW = yTex.sample(linearS, clamp(sampleUV + float2(-invLuma.x, 0.0), lumaMin, lumaMax)).r;
        half yE = yTex.sample(linearS, clamp(sampleUV + float2( invLuma.x, 0.0), lumaMin, lumaMax)).r;
        yVal = applyContrastAdaptiveSharpenLumaHalf(yVal, yN, yS, yW, yE, half(clamp(uniforms.sharpness, 0.0, 1.0)));
    }
    half3 rgb = ycbcrToRGBHalf(yVal, cbcr.x, cbcr.y, uniforms.ycbcrRangeMode, uniforms.ycbcrMatrixMode);

    half3 halationEnergy = half3(0.0);
    if (FC_CRT_PHOSPHOR && uniforms.phosphorGlow > 0.001) {
        halationEnergy = halationTex.sample(linearS, sampleUV).rgb;
    }

    half3 base = applyEffectsAndFinalizeColorSpaceHalf(rgb, sampleUV, uniforms, lutTex);
    return half4(encodeOutputHalf(applyCRTOpticsHalf(base, halationEnergy, in.texCoord, sampleUV, uniforms), uniforms), half(1.0));
}

// MARK: - Stage C: Temporal LCD Ghosting Blend

struct GhostBlendOut {
    half4 display [[color(0)]];
    half4 history [[color(1)]];
};

fragment GhostBlendOut fragmentGhostBlend(VertexOut in [[stage_in]],
                                          texture2d<half, access::sample> currTex [[texture(0)]],
                                          texture2d<half, access::sample> prevTex [[texture(1)]],
                                          constant float &intensity [[buffer(0)]]) {
    constexpr sampler s(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
    half3 c = sanitizeFiniteHalf3(currTex.sample(s, in.texCoord).rgb);
    half3 p = sanitizeFiniteHalf3(prevTex.sample(s, in.texCoord).rgb);
    half decay = (intensity > 0.001) ? half(mix(0.28, 0.90, clamp(intensity, 0.0, 1.0))) : half(0.0);
    half4 blended = half4(mix(c, p, decay), half(1.0));
    GhostBlendOut out;
    out.display = blended;
    out.history = blended;
    return out;
}

// Deferred ST.2084 PQ encode stage used when a custom .metal shader runs on an HDR10 PQ target.
// The input is extended-linear Display P3 (mode 4); convert it to BT.2020 before the PQ curve.
fragment half4 fragmentEncodePQ(VertexOut in [[stage_in]],
                                texture2d<half, access::sample> srcTex [[texture(0)]]) {
    constexpr sampler s(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
    float3 linearP3 = float3(sanitizeFiniteHalf3(srcTex.sample(s, in.texCoord).rgb));
    return half4(linearBT2020ToPQHalf(convertGamut(linearP3, 1u, 3u)), half(1.0));
}
