#include "ShaderTypes.h"

struct VSOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VSOut vs_main(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    VSOut o;
    o.pos = float4(p[vid], 0.0, 1.0);
    // uv: (0,0) — top-left of the screen, y goes down
    o.uv = float2(p[vid].x * 0.5 + 0.5, 1.0 - (p[vid].y * 0.5 + 0.5));
    return o;
}

// Monado PSVR2 optical calibration & LUT extrapolation constants
constant float FX = 0.3585564;
constant float FY = 0.3762281;
constant float PI = 3.14159265358979;
constant float GREEN_Y_OFFSET = -0.0002302693;
constant float CALIB_SCALE_X = 0.9803922 * 0.9394987;
constant float CALIB_SCALE_Y = 0.9394987;
constant float TAN_CENTER_L = 0.6603788;
constant float TAN_CENTER_R = 0.3396213;
constant float PANEL_EYE_DISP = 0.021;
constant float CAM_ACTIVE_WIDTH_NORM = 1016.0 / 1024.0;

// Returns the valid UV sub-rectangle (minU, minV, maxU, maxV) for an eye so bilinear
// filtering and 5-tap CAS never bleed across the 0.5 SBS/TB stereo seam.
static float4 eye_uv_bounds(int stereo, int eye, float2 margin) {
    if (stereo == 1) {
        float u0 = (eye == 1 ? 0.5 : 0.0) + margin.x;
        float u1 = (eye == 1 ? 1.0 : 0.5) - margin.x;
        return float4(u0, margin.y, max(u0, u1), max(margin.y, 1.0 - margin.y));
    } else if (stereo == 2) {
        float v0 = (eye == 1 ? 0.5 : 0.0) + margin.y;
        float v1 = (eye == 1 ? 1.0 : 0.5) - margin.y;
        return float4(margin.x, v0, max(margin.x, 1.0 - margin.x), max(v0, v1));
    }
    return float4(margin.x, margin.y, max(margin.x, 1.0 - margin.x), max(margin.y, 1.0 - margin.y));
}

static float2 apply_stereo_packing(float2 uv,
                                   int stereo,
                                   int eye,
                                   float shift,
                                   float2 seamMargin,
                                   thread bool &valid,
                                   thread float &edgeWeight) {
    float u = uv.x + shift;
    float v = uv.y;
    if (u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0) {
        valid = false;
        edgeWeight = 0.0;
        return float2(0.0);
    }
    if (shift != 0.0) {
        float shiftFeather = smoothstep(0.0, 0.006, u) * (1.0 - smoothstep(0.994, 1.0, u));
        edgeWeight *= shiftFeather;
    }
    if (stereo == 1) {
        u = u * 0.5 + (eye == 1 ? 0.5 : 0.0);
    } else if (stereo == 2) {
        v = v * 0.5 + (eye == 1 ? 0.5 : 0.0);
    }
    float4 bounds = eye_uv_bounds(stereo, eye, seamMargin);
    return clamp(float2(u, v), bounds.xy, bounds.zw);
}

static float2 project_dir(float3 w,
                          int mode,
                          int mainStereo,
                          int eye,
                          float fovRad,
                          float shift,
                          float mainAspect,
                          float4 wallParams,
                          float2 seamMargin,
                          thread bool &valid,
                          thread int &wallSlot,
                          thread int &activeStereo,
                          thread float &edgeWeight) {
    float u = 0.0, v = 0.0;
    valid = true;
    wallSlot = 1;
    activeStereo = mainStereo;
    edgeWeight = 1.0;

    if (mode == 2) {
        // equidistant fisheye, forward axis -Z
        float cosT = clamp(-w.z, -1.0, 1.0);
        float theta = acos(cosT);
        float maxTheta = fovRad * 0.5;
        if (theta > maxTheta) { valid = false; edgeWeight = 0.0; return float2(0.0); }
        edgeWeight = 1.0 - smoothstep(max(0.0, maxTheta - 0.008), maxTheta, theta);
        float2 xy = w.xy;
        float len = length(xy);
        float2 d = len > 1e-6 ? xy / len : float2(0.0);
        float r = theta / fovRad; // 0..0.5 at the edge
        u = 0.5 + r * d.x;
        v = 0.5 - r * d.y;
    } else if (mode == 3) {
        // Virtual curved OLED cinema screen with anti-aliased soft bezel
        if (w.z >= -1e-4) { valid = false; edgeWeight = 0.0; return float2(0.0); }
        float lon = atan2(w.x, -w.z);
        float cylY = w.y / max(1e-4, length(w.xz));
        float halfW = 0.62;
        float halfH = halfW / max(0.5, mainAspect);
        if (fabs(lon) > halfW || fabs(cylY) > halfH) { valid = false; edgeWeight = 0.0; return float2(0.0); }
        float wx = 1.0 - smoothstep(max(0.0, halfW - 0.006), halfW, fabs(lon));
        float wy = 1.0 - smoothstep(max(0.0, halfH - 0.006), halfH, fabs(cylY));
        edgeWeight = wx * wy;
        u = (lon / halfW) * 0.5 + 0.5;
        v = 0.5 - (cylY / halfH) * 0.5;
    } else if (mode == 4) {
        // Multi-Screen Wall: 3 curved screens at -48 deg, 0 deg, +48 deg
        if (w.z >= -1e-4) { valid = false; edgeWeight = 0.0; return float2(0.0); }
        float lon = atan2(w.x, -w.z);
        float cylY = w.y / max(1e-4, length(w.xz));
        float halfW = 0.36;
        float centers[3] = { -PSVR2_WALL_ANGLE_RAD, 0.0, PSVR2_WALL_ANGLE_RAD };
        float aspects[3] = { max(0.5, wallParams.x), max(0.5, mainAspect), max(0.5, wallParams.y) };
        int stereos[3]   = { int(wallParams.z), mainStereo, int(wallParams.w) };
        valid = false;
        for (int s = 0; s < 3; s++) {
            float dLon = lon - centers[s];
            float halfH = halfW / aspects[s];
            if (fabs(dLon) <= halfW && fabs(cylY) <= halfH) {
                u = (dLon / halfW) * 0.5 + 0.5;
                v = 0.5 - (cylY / halfH) * 0.5;
                float wx = 1.0 - smoothstep(max(0.0, halfW - 0.005), halfW, fabs(dLon));
                float wy = 1.0 - smoothstep(max(0.0, halfH - 0.005), halfH, fabs(cylY));
                edgeWeight = wx * wy;
                wallSlot = s;
                activeStereo = stereos[s];
                valid = true;
                break;
            }
        }
        if (!valid) { edgeWeight = 0.0; return float2(0.0); }
    } else {
        float lon = atan2(w.x, -w.z);
        float lat = asin(clamp(w.y, -1.0, 1.0));
        if (mode == 1) {
            // half-equirect 180° with soft rear terminator
            float halfPi = PI * 0.5;
            if (fabs(lon) > halfPi) { valid = false; edgeWeight = 0.0; return float2(0.0); }
            edgeWeight = 1.0 - smoothstep(halfPi - 0.012, halfPi, fabs(lon));
            u = lon / PI + 0.5;
        } else {
            u = lon / (2.0 * PI) + 0.5;
        }
        v = 0.5 - lat / PI;
    }

    float slotShift = activeStereo == 0 ? 0.0 : shift;
    return apply_stereo_packing(float2(u, v), activeStereo, eye, slotShift, seamMargin, valid, edgeWeight);
}

// Compute undistorted tangent coordinates (x right, y down) for a given channel (0=R, 1=G, 2=B).
static float2 undistort_channel(float local_x, float local_y, float scaleCh, float k3, float k4, int ch) {
    float ny = local_y + (ch == 1 ? GREEN_Y_OFFSET : 0.0);
    float a = local_x * scaleCh;
    float b = ny * scaleCh;
    return float2(k3 * a - k4 * b, k4 * a + k3 * b);
}

// Frames come in native YUV 4:2:0 (a third of the memory of BGRA: critical
// for 8K) and are converted to RGB here
static float3 yuv_to_rgb(float y, float2 cbcr, bool fullRange, bool bt2020) {
    if (!fullRange) {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        cbcr = (cbcr - 128.0 / 255.0) * (255.0 / 224.0);
    } else {
        cbcr -= 0.5;
    }
    float3 rgb;
    if (bt2020) {
        rgb = float3(y + 1.4746 * cbcr.y,
                     y - 0.16455 * cbcr.x - 0.57135 * cbcr.y,
                     y + 1.8814 * cbcr.x);
    } else { // BT.709
        rgb = float3(y + 1.5748 * cbcr.y,
                     y - 0.1873 * cbcr.x - 0.4681 * cbcr.y,
                     y + 1.8556 * cbcr.x);
    }
    return saturate(rgb);
}

// CIE 1931 linear matrix from ITU-R BT.2020 to ITU-R BT.709 / sRGB primaries
static float3 bt2020_to_bt709(float3 c) {
    return float3(
         1.660491 * c.r - 0.587641 * c.g - 0.072850 * c.b,
        -0.124550 * c.r + 1.132900 * c.g - 0.008349 * c.b,
        -0.018151 * c.r - 0.100579 * c.g + 1.118730 * c.b
    );
}

// SMPTE ST 2084 (PQ) EOTF -> linear light normalized to 10,000 nits = 1.0
static float3 pq_eotf(float3 n) {
    n = max(n, float3(0.0));
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 np = pow(n, 1.0 / m2);
    float3 num = max(np - c1, float3(0.0));
    float3 den = max(c2 - c3 * np, float3(1e-5));
    return pow(num / den, 1.0 / m1);
}

// ITU-R BT.2100 HLG inverse OETF + OOTF (gamma 1.2) -> linear light where 1.0 = SDR diffuse white
static float3 hlg_to_linear(float3 e) {
    e = max(e, float3(0.0));
    const float a = 0.17883277;
    const float b = 0.28466892; // 1 - 4a
    const float c = 0.55991073; // 0.5 - a * ln(4a)
    float3 scene = select((exp((e - c) / a) + b) / 12.0, (e * e) / 3.0, e <= 0.5);
    float y = max(1e-5, dot(scene, float3(0.2627, 0.6780, 0.0593)));
    // Scale so scene 0.5 (HLG 75% reference white) maps to 1.0 diffuse white
    return scene * pow(y, 0.2) * 2.6;
}

// Luminance-preserving filmic HDR tone mapper for VR OLED display (white point ~1000 nits -> 1.0)
static float3 tonemap_hdr_linear(float3 lin, bool isBt2020) {
    if (isBt2020) {
        lin = bt2020_to_bt709(lin);
    }
    lin = max(lin, float3(0.0));
    float luma = dot(lin, float3(0.2126, 0.7152, 0.0722));
    if (luma > 1e-5) {
        // Extended Reinhard with white point at 5.5x SDR diffuse white (~1100 nits)
        const float whiteSq = 30.25;
        float mappedLuma = (luma * (1.0 + luma / whiteSq)) / (1.0 + luma);
        float3 scaled = lin * (mappedLuma / luma);
        // Subtle highlight desaturation prevents neon clipping on intense speculars
        float desat = smoothstep(1.0, 4.5, luma) * 0.35;
        lin = mix(scaled, float3(mappedLuma), desat);
    }
    return pow(saturate(lin), float3(1.0 / 2.2));
}

// Apply HDR/BT.2020 color pipeline and per-file OLED Mura Guard / Gamma / Saturation controls
static float3 apply_color_pipeline(float3 rgb,
                                   bool bt2020,
                                   int transferFunc,
                                   float4 imageControls) {
    if (transferFunc == 1) {
        // PQ ST.2084: 203 nits reference diffuse white
        float3 lin = pq_eotf(rgb) * (10000.0 / 203.0);
        rgb = tonemap_hdr_linear(lin, bt2020);
    } else if (transferFunc == 2) {
        // HLG BT.2100
        float3 lin = hlg_to_linear(rgb);
        rgb = tonemap_hdr_linear(lin, bt2020);
    } else if (bt2020) {
        // 10-bit BT.2020 SDR: convert gamut in linear light to prevent desaturated reds/greens
        float3 lin = pow(max(rgb, float3(0.0)), float3(2.2));
        lin = max(bt2020_to_bt709(lin), float3(0.0));
        rgb = pow(saturate(lin), float3(1.0 / 2.2));
    }

    // Per-file OLED Mura Guard (soft-knee black point toe crush)
    float blackPoint = imageControls.x;
    if (blackPoint > 0.0005) {
        float3 lifted = saturate((rgb - blackPoint) / max(1e-4, 1.0 - blackPoint));
        float3 knee = smoothstep(float3(0.0), float3(blackPoint * 1.6), rgb);
        rgb = lifted * knee;
    }

    // Per-file Gamma adjustment
    float gamma = imageControls.y;
    if (fabs(gamma - 1.0) > 0.01) {
        rgb = pow(max(rgb, float3(0.0)), float3(1.0 / max(0.5, gamma)));
    }

    // Per-file Saturation adjustment
    float sat = imageControls.z;
    if (fabs(sat - 1.0) > 0.01) {
        float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        rgb = saturate(mix(float3(luma), rgb, sat));
    }
    return rgb;
}

static float to_luma01(float y, bool fullRange) {
    return fullRange ? y : saturate((y - 16.0 / 255.0) * (255.0 / 219.0));
}

static float sample_luma01(texture2d<float> texY,
                           float2 uv,
                           bool isBGRA,
                           bool fullRange,
                           sampler smp) {
    if (isBGRA) {
        return dot(texY.sample(smp, uv).rgb, float3(0.299, 0.587, 0.114));
    }
    return to_luma01(texY.sample(smp, uv).r, fullRange);
}

static float3 sample_video_color(texture2d<float> texY,
                                 texture2d<float> texCbCr,
                                 float2 uv,
                                 bool isBGRA,
                                 bool fullRange,
                                 bool bt2020,
                                 int transferFunc,
                                 float4 imageControls,
                                 sampler smp,
                                 thread float &outLuma) {
    float3 rgb;
    if (isBGRA) {
        rgb = texY.sample(smp, uv).rgb;
        outLuma = dot(rgb, float3(0.299, 0.587, 0.114));
    } else {
        float yv = texY.sample(smp, uv).r;
        float2 cc = texCbCr.sample(smp, uv).rg;
        outLuma = to_luma01(yv, fullRange);
        rgb = yuv_to_rgb(yv, cc, fullRange, bt2020);
    }
    return apply_color_pipeline(rgb, bt2020, transferFunc, imageControls);
}

// Single-pass Contrast Adaptive Sharpening computed once on the green channel's luminance
static float compute_cas_delta(texture2d<float> texY,
                               float2 uv,
                               float yc,
                               bool isBGRA,
                               bool fullRange,
                               float sharpAmount,
                               float4 uvBounds,
                               sampler smp) {
    float2 texel = 1.0 / float2(max(1u, texY.get_width()), max(1u, texY.get_height()));
    float yn = sample_luma01(texY, clamp(uv + float2(0.0, -texel.y), uvBounds.xy, uvBounds.zw), isBGRA, fullRange, smp);
    float ys = sample_luma01(texY, clamp(uv + float2(0.0,  texel.y), uvBounds.xy, uvBounds.zw), isBGRA, fullRange, smp);
    float ye = sample_luma01(texY, clamp(uv + float2( texel.x, 0.0), uvBounds.xy, uvBounds.zw), isBGRA, fullRange, smp);
    float yw = sample_luma01(texY, clamp(uv + float2(-texel.x, 0.0), uvBounds.xy, uvBounds.zw), isBGRA, fullRange, smp);
    float mn = min(yc, min(min(yn, ys), min(ye, yw)));
    float mx = max(yc, max(max(yn, ys), max(ye, yw)));
    float amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
    float w = amp * mix(-0.04, -0.19, saturate(sharpAmount));
    float ycSharp = clamp((yc + w * (yn + ys + ye + yw)) / (1.0 + 4.0 * w), 0.0, 1.0);
    return clamp(ycSharp - yc, -0.22, 0.22);
}

// Unpack per-wall video flags from p7.z / p7.w
static void unpack_video_flags(float packedFlags,
                               thread bool &isBGRA,
                               thread bool &fullRange,
                               thread bool &bt2020,
                               thread int &transferFunc) {
    int bits = int(packedFlags + 0.5);
    isBGRA = (bits & PSVR2_VIDFLAG_BGRA) != 0;
    fullRange = (bits & PSVR2_VIDFLAG_FULLRANGE) != 0;
    bt2020 = (bits & PSVR2_VIDFLAG_BT2020) != 0;
    if ((bits & PSVR2_VIDFLAG_TF_PQ) != 0) {
        transferFunc = 1;
    } else if ((bits & PSVR2_VIDFLAG_TF_HLG) != 0) {
        transferFunc = 2;
    } else {
        transferFunc = 0;
    }
}

// Theater Ambilight & dimmed space backdrop outside the Cinema 2D / Multi-Wall screen
static float3 compute_theater_ambilight(float3 wDir,
                                        int mode,
                                        int mainStereo,
                                        int eye,
                                        float mainAspect,
                                        float4 wallParams,
                                        float4 imageControls,
                                        bool mainBGRA,
                                        bool mainFullRange,
                                        bool mainBt2020,
                                        int mainTransferFunc,
                                        texture2d<float> videoY,
                                        texture2d<float> videoCbCr,
                                        texture2d<float> envTex,
                                        sampler smp) {
    float ambStrength = imageControls.w;
    if (ambStrength <= 0.005 || (mode != 3 && mode != 4)) {
        return float3(0.0);
    }

    // Subtle dimmed nebula environment (10%) gives spatial orientation without Fresnel glare
    float lon = atan2(wDir.x, -wDir.z);
    float lat = asin(clamp(wDir.y, -1.0, 1.0));
    float2 envUV = float2(lon / (2.0 * PI) + 0.5, 0.5 - lat / PI);
    float3 ambient = envTex.sample(smp, envUV).rgb * (0.10 * ambStrength);

    if (wDir.z >= -1e-4) {
        return ambient;
    }

    float cylY = wDir.y / max(1e-4, length(wDir.xz));
    float halfW = (mode == 3) ? 0.62 : 0.36;
    float dLon = lon;
    float activeAspect = max(0.5, mainAspect);
    if (mode == 4) {
        if (lon < -PSVR2_WALL_ANGLE_RAD * 0.5) {
            dLon = lon + PSVR2_WALL_ANGLE_RAD;
            activeAspect = max(0.5, wallParams.x);
        } else if (lon > PSVR2_WALL_ANGLE_RAD * 0.5) {
            dLon = lon - PSVR2_WALL_ANGLE_RAD;
            activeAspect = max(0.5, wallParams.y);
        }
    }
    float halfH = halfW / activeAspect;
    float dx = max(0.0, fabs(dLon) - halfW);
    float dy = max(0.0, fabs(cylY) - halfH);
    float dist = length(float2(dx, dy));

    // Halo reaches ~24 degrees (0.42 rad) around the screen bezel
    if (dist < 0.42) {
        float2 borderUV = float2(clamp((dLon / halfW) * 0.5 + 0.5, 0.05, 0.95),
                                 clamp(0.5 - (cylY / halfH) * 0.5, 0.05, 0.95));
        float2 uv1 = mix(float2(0.5), borderUV, 0.85);
        float2 uv2 = mix(float2(0.5), borderUV, 0.65);
        bool dummyValid = true;
        float dummyEdge = 1.0;
        float2 p1 = apply_stereo_packing(uv1, mainStereo, eye, 0.0, float2(0.002), dummyValid, dummyEdge);
        float2 p2 = apply_stereo_packing(uv2, mainStereo, eye, 0.0, float2(0.002), dummyValid, dummyEdge);
        float l1, l2;
        float3 c1 = sample_video_color(videoY, videoCbCr, p1, mainBGRA, mainFullRange, mainBt2020, mainTransferFunc, imageControls, smp, l1);
        float3 c2 = sample_video_color(videoY, videoCbCr, p2, mainBGRA, mainFullRange, mainBt2020, mainTransferFunc, imageControls, smp, l2);
        float3 glowColor = (c1 * 0.65 + c2 * 0.35);
        float halo = exp(-dist * 7.2) * smoothstep(0.42, 0.0, dist) * (0.28 * ambStrength);
        ambient += glowColor * halo;
    }
    return saturate(ambient);
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        constant ShaderUniforms &uni [[buffer(0)]],
                        device const packed_float3 *lut [[buffer(1)]],
                        texture2d<float> videoY [[texture(0)]],
                        texture2d<float> ui [[texture(1)]],
                        texture2d<float> videoCbCr [[texture(2)]],
                        texture2d<float> camL [[texture(3)]],
                        texture2d<float> camR [[texture(4)]],
                        texture2d<float> wallLY [[texture(5)]],
                        texture2d<float> wallLCbCr [[texture(6)]],
                        texture2d<float> wallRY [[texture(7)]],
                        texture2d<float> wallRCbCr [[texture(8)]],
                        texture2d<float> envTex [[texture(9)]]) {
    constexpr sampler smp(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    constexpr sampler uiSmp(mag_filter::linear, min_filter::linear, mip_filter::linear, max_anisotropy(4), address::clamp_to_edge);

    bool hasVideo = uni.p4.x > 0.5;
    bool fullRange = uni.p4.y > 0.5;
    bool bt2020 = uni.p4.z > 0.5;
    bool mainBGRA = uni.p4.w > 0.5;
    int mainTransferFunc = int(uni.p8.w + 0.5);

    int mode = int(uni.p0.x);
    int stereo = int(uni.p0.y);
    float fovRad = uni.p0.z;
    float flipV = uni.p0.w;
    float zoom = max(1.0, uni.p6.z);
    float aspect = max(0.5, uni.p6.w);

    int eye = in.uv.x < 0.5 ? 0 : 1;
    float fU = eye == 0 ? in.uv.x * 2.0 : (in.uv.x - 0.5) * 2.0;
    float fV = in.uv.y;

    float4 c = eye == 0 ? uni.calibL : uni.calibR;
    float k1 = c.x, k2 = c.y, k3 = c.z, k4 = c.w;

    float local_x = k1 + (fU * 2.0 - 1.0) * CALIB_SCALE_X;
    float local_y = k2 + (fV * 2.0 - 1.0) * CALIB_SCALE_Y;

    float Rs = (local_x * local_x + local_y * local_y) * 1023.0;
    int idx = int(Rs);
    float3 scale;
    if (idx > -1 && idx + 1 < 1024) {
        float frac = Rs - float(idx);
        float3 t1 = float3(lut[idx + 1]);
        float3 t0 = float3(lut[idx]);
        scale = frac * t1 + (1.0 - frac) * t0;
    } else {
        float v = Rs - 1023.0;
        scale = float3(v * 0.003648639 + 1.592586,
                       v * 0.004862547 + 1.692979,
                       v * 0.007425308 + 1.841771);
    }

    float cxTan = eye == 0 ? TAN_CENTER_L : TAN_CENTER_R;
    float3 rgb = float3(0.0);

    // Scanout correction: the panel scans top to bottom, so row uv.y sees
    // the pose time-shifted relative to the middle of the frame
    float3 gyroW = uni.p1.xyz;
    float rowTime = (in.uv.y - 0.5) * uni.p1.w;

    // Green-channel undistorted tangent coordinates shared by sweet-spot focus, ambilight, passthrough, and UI panel
    float2 greenTan = undistort_channel(local_x, local_y, scale[1], k3, k4, 1);
    float greenUvx = greenTan.x * FX + cxTan;
    float greenUvy = greenTan.y * FY + 0.5;
    bool greenInLens = (greenUvx >= 0.0 && greenUvx <= 1.0 && greenUvy >= 0.0 && greenUvy <= 1.0);

    float focusMask = 1.0 - smoothstep(0.16, 0.68, length(greenTan));
    float sharpAmount = saturate(uni.p8.z) * focusMask;

    // Safe 1.5-chroma-texel margin prevents bilinear & 5-tap CAS bleed across the 0.5 stereo seam
    float2 seamMargin = 1.5 / float2(max(2u, videoY.get_width() / 2u), max(2u, videoY.get_height() / 2u));

    // Precompute green world ray for theater ambilight
    float3 greenDir = normalize(float3(greenTan.x / zoom, -greenTan.y * flipV / zoom, -1.0));
    float3 greenW = (uni.rot * float4(greenDir, 0.0)).xyz;
    greenW = normalize(greenW + cross(gyroW, greenW) * rowTime);

    float3 bgRgb = float3(0.0);
    if (hasVideo && greenInLens && (mode == 3 || mode == 4)) {
        bgRgb = compute_theater_ambilight(
            greenW, mode, stereo, eye, aspect, uni.p10, uni.p9,
            mainBGRA, fullRange, bt2020, mainTransferFunc,
            videoY, videoCbCr, envTex, smp);
    }

    bool chromatic = uni.p2.x > 0.5;
    int chFrom = chromatic ? 0 : 1;
    int chTo = chromatic ? 2 : 1;

    float casDelta = 0.0;
    float greenEdgeWeight = 0.0;
    bool anyValidVideo = false;

    for (int ch = chFrom; ch <= chTo; ch++) {
        float2 tanXY = (ch == 1) ? greenTan : undistort_channel(local_x, local_y, scale[ch], k3, k4, ch);

        // Outside the render area (per-eye uv outside [0,1]) — black
        float uvx = tanXY.x * FX + cxTan;
        float uvy = tanXY.y * FY + 0.5;
        if (uvx < 0.0 || uvx > 1.0 || uvy < 0.0 || uvy > 1.0) {
            continue;
        }

        float3 w;
        if (ch == 1) {
            w = greenW;
        } else {
            float3 dir = normalize(float3(tanXY.x / zoom, -tanXY.y * flipV / zoom, -1.0));
            w = (uni.rot * float4(dir, 0.0)).xyz;
            w = normalize(w + cross(gyroW, w) * rowTime);
        }

        // p6.y — video depth: per-eye shift, mirrored between the eyes;
        // positive pushes the scene away, zero (default) leaves it untouched
        float depthShift = stereo == 0 ? 0.0 : (eye == 0 ? uni.p6.y : -uni.p6.y);
        bool valid;
        int wallSlot;
        int activeStereo;
        float edgeWeight;
        float2 uv = project_dir(w, mode, stereo, eye, fovRad, depthShift, aspect, uni.p10, seamMargin,
                                valid, wallSlot, activeStereo, edgeWeight);
        if (!valid) {
            if (chromatic) {
                rgb[ch] = bgRgb[ch];
            } else {
                rgb = bgRgb;
            }
            continue;
        }

        anyValidVideo = true;
        if (ch == 1) {
            greenEdgeWeight = edgeWeight;
        }

        float3 sampled;
        if (hasVideo) {
            float yc = 0.0;
            if (mode == 4 && wallSlot == 0 && uni.p7.x > 0.5) {
                bool wBGRA, wFull, wBt2020;
                int wTF;
                unpack_video_flags(uni.p7.z, wBGRA, wFull, wBt2020, wTF);
                sampled = sample_video_color(wallLY, wallLCbCr, uv, wBGRA, wFull, wBt2020, wTF, uni.p9, smp, yc);
                if (ch == 1 && sharpAmount > 0.005) {
                    casDelta = compute_cas_delta(wallLY, uv, yc, wBGRA, wFull, sharpAmount, eye_uv_bounds(activeStereo, eye, seamMargin), smp);
                }
            } else if (mode == 4 && wallSlot == 2 && uni.p7.y > 0.5) {
                bool wBGRA, wFull, wBt2020;
                int wTF;
                unpack_video_flags(uni.p7.w, wBGRA, wFull, wBt2020, wTF);
                sampled = sample_video_color(wallRY, wallRCbCr, uv, wBGRA, wFull, wBt2020, wTF, uni.p9, smp, yc);
                if (ch == 1 && sharpAmount > 0.005) {
                    casDelta = compute_cas_delta(wallRY, uv, yc, wBGRA, wFull, sharpAmount, eye_uv_bounds(activeStereo, eye, seamMargin), smp);
                }
            } else {
                sampled = sample_video_color(videoY, videoCbCr, uv, mainBGRA, fullRange, bt2020, mainTransferFunc, uni.p9, smp, yc);
                if (ch == 1 && sharpAmount > 0.005) {
                    casDelta = compute_cas_delta(videoY, uv, yc, mainBGRA, fullRange, sharpAmount, eye_uv_bounds(activeStereo, eye, seamMargin), smp);
                }
            }
            sampled = mix(bgRgb, sampled, edgeWeight);
        } else {
            // Pure OLED black fallback when no file is open and environment texture is still loading
            sampled = float3(0.02);
        }

        if (chromatic) {
            rgb[ch] = sampled[ch];
        } else {
            rgb = sampled;
        }
    }

    // Apply single-pass CAS luminance delta once after the chromatic loop
    if (anyValidVideo && fabs(casDelta) > 1e-5) {
        rgb = saturate(rgb + casDelta * greenEdgeWeight);
    }

    // Passthrough: view from the headset's front cameras with highlight roll-off & screen-reader micro-contrast
    if (uni.p5.x > 0.5) {
        float ptZoom = max(1.0, uni.p8.x);
        float ptOpacity = clamp(uni.p8.y, 0.0, 1.0);
        float3 dir = normalize(float3(greenTan.x / ptZoom, -greenTan.y / ptZoom, -1.0));
        float theta = acos(clamp(-dir.z, -1.0, 1.0));
        float r = theta / uni.p5.y;
        if (r <= 0.5) {
            float2 xy = dir.xy;
            float len = length(xy);
            float2 d = len > 1e-6 ? xy / len : float2(0.0);
            int camMode = int(uni.p5.w);
            bool stereoMode = camMode == 2;
            bool useR = camMode == 1 || (stereoMode && eye == 1);
            float shift = stereoMode ? (eye == 0 ? uni.p6.x : -uni.p6.x) : 0.0;

            float rawU = 0.5 + r * d.x + shift;
            float rawV = 0.5 - r * d.y;
            if (rawU >= 0.0 && rawU <= 1.0 && rawV >= 0.0 && rawV <= 1.0) {
                // The 1016x1016 active frame sits in a 1024-wide BC4 texture; clamp away from the 8-px right padding
                float minU = 0.5 / 1024.0;
                float maxU = (1016.0 - 0.5) / 1024.0;
                float minV = 0.5 / 1016.0;
                float maxV = (1016.0 - 0.5) / 1016.0;
                float u = clamp(rawU * CAM_ACTIVE_WIDTH_NORM, minU, maxU);
                float v = clamp(rawV, minV, maxV);
                float2 camTexel = float2(1.0 / 1024.0, 1.0 / 1016.0);

                float g, gn, gs, ge, gw;
                if (useR) {
                    g  = camR.sample(smp, float2(u, v)).r;
                    gn = camR.sample(smp, float2(u, max(minV, v - camTexel.y))).r;
                    gs = camR.sample(smp, float2(u, min(maxV, v + camTexel.y))).r;
                    ge = camR.sample(smp, float2(min(maxU, u + camTexel.x), v)).r;
                    gw = camR.sample(smp, float2(max(minU, u - camTexel.x), v)).r;
                } else {
                    g  = camL.sample(smp, float2(u, v)).r;
                    gn = camL.sample(smp, float2(u, max(minV, v - camTexel.y))).r;
                    gs = camL.sample(smp, float2(u, min(maxV, v + camTexel.y))).r;
                    ge = camL.sample(smp, float2(min(maxU, u + camTexel.x), v)).r;
                    gw = camL.sample(smp, float2(max(minU, u - camTexel.x), v)).r;
                }
                // Micro-contrast unsharp mask improves readability of small Mac monitor text
                float gAvg = 0.25 * (gn + gs + ge + gw);
                float gSharp = clamp(g + (g - gAvg) * 0.55, 0.0, 1.0);
                // C1-continuous highlight shoulder prevents bright LCD/OLED monitors from clipping to flat white
                float x = gSharp * uni.p5.z;
                float mapped = x <= 0.65 ? x : (1.0 - 0.35 * exp(-(x - 0.65) / 0.35));
                float feather = smoothstep(0.0, 0.015, rawU) * (1.0 - smoothstep(0.985, 1.0, rawU))
                              * (1.0 - smoothstep(0.485, 0.50, r));
                float3 camRgb = float3(saturate(mapped) * feather);
                rgb = mix(rgb, camRgb, ptOpacity);
            } else {
                rgb = mix(rgb, float3(0.0), ptOpacity);
            }
        } else {
            rgb = mix(rgb, float3(0.0), ptOpacity);
        }
    }

    // Control panel: anchored in space along the gaze direction with per-scanline rolling-shutter compensation
    float panelAlpha = saturate(uni.p2.y);
    if (panelAlpha > 0.005) {
        float3 wDir = normalize((uni.rot * float4(greenTan.x, -greenTan.y, -1.0, 0.0)).xyz);
        wDir = normalize(wDir + cross(gyroW, wDir) * rowTime);
        float3 pDir = (uni.panelInv * float4(wDir, 0.0)).xyz;
        if (pDir.z < -1e-3) {
            float panelDisp = uni.p11.x > 0.001 ? uni.p11.x : PANEL_EYE_DISP;
            float disp = eye == 0 ? panelDisp : -panelDisp;
            float2 pc = uni.p3.xy;
            float2 ph = uni.p3.zw;
            float pu = (pDir.x / -pDir.z - disp - pc.x) / (2.0 * ph.x) + 0.5;
            float pv = (pDir.y / -pDir.z - pc.y) / (2.0 * ph.y) + 0.5;
            if (pu >= -PSVR2_UI_MARGIN_U && pu <= 1.0 + PSVR2_UI_MARGIN_U &&
                pv >= -PSVR2_UI_MARGIN_V && pv <= 1.0 + PSVR2_UI_MARGIN_V) {
                float2 tuv = float2(pu, 1.0 - pv);
                float4 uiC = ui.sample(uiSmp, tuv);

                // Anti-aliased SDF virtual cursor: crisp white core, dark outline, and soft drop shadow
                float panelAspect = ph.x / max(1e-4, ph.y);
                float2 dvec = (tuv - uni.p2.zw) * float2(panelAspect, 1.0);
                float dcur = length(dvec);
                if (dcur < 0.028) {
                    float shadow = (1.0 - smoothstep(0.018, 0.027, dcur)) * 0.45;
                    float border = 1.0 - smoothstep(0.0175, 0.0205, dcur);
                    float core   = 1.0 - smoothstep(0.0120, 0.0150, dcur);
                    float4 curC  = float4(float3(core), saturate(max(border, shadow)));
                    uiC = uiC * (1.0 - curC.a) + curC;
                }

                uiC *= panelAlpha;
                rgb = rgb * (1.0 - uiC.a) + uiC.rgb; // premultiplied alpha
            }
        }
    }

    // Interleaved Gradient Noise dithering eliminates 8-bit quantization banding on dark OLED gradients
    // while keeping true black (0,0,0) pixels completely turned off.
    if (any(rgb > float3(0.0005))) {
        float ign = fract(52.9829189 * fract(dot(in.pos.xy, float2(0.06711056, 0.00583715))));
        rgb = saturate(rgb + (ign - 0.5) / 255.0);
    }

    return float4(rgb, 1.0);
}
