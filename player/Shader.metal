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

static float2 apply_stereo_packing(float2 uv, int stereo, int eye, float shift) {
    float u = uv.x;
    float v = uv.y;
    if (shift != 0.0) {
        u = clamp(u + shift, 0.0, 1.0);
    }
    if (stereo == 1) {
        u = u * 0.5 + (eye == 1 ? 0.5 : 0.0);
    } else if (stereo == 2) {
        v = v * 0.5 + (eye == 1 ? 0.5 : 0.0);
    }
    return float2(u, v);
}

static float2 project_dir(float3 w, int mode, int stereo, int eye, float fovRad, float shift, float aspect, thread bool &valid, thread int &wallSlot) {
    float u = 0.0, v = 0.0;
    valid = true;
    wallSlot = 1;
    if (mode == 2) {
        // equidistant fisheye, forward axis -Z
        float cosT = clamp(-w.z, -1.0, 1.0);
        float theta = acos(cosT);
        if (theta > fovRad * 0.5) { valid = false; return float2(0.0); }
        float2 xy = w.xy;
        float len = length(xy);
        float2 d = len > 1e-6 ? xy / len : float2(0.0);
        float r = theta / fovRad; // 0..0.5 at the edge
        u = 0.5 + r * d.x;
        v = 0.5 - r * d.y;
    } else if (mode == 3) {
        // Virtual curved OLED cinema screen
        if (w.z >= -1e-4) { valid = false; return float2(0.0); }
        float lon = atan2(w.x, -w.z);
        float cylY = w.y / max(1e-4, length(w.xz));
        float halfW = 0.62;
        float halfH = halfW / max(0.5, aspect);
        if (fabs(lon) > halfW || fabs(cylY) > halfH) { valid = false; return float2(0.0); }
        u = (lon / halfW) * 0.5 + 0.5;
        v = 0.5 - (cylY / halfH) * 0.5;
    } else if (mode == 4) {
        // Multi-Screen Wall: 3 curved screens at -48 deg, 0 deg, +48 deg
        if (w.z >= -1e-4) { valid = false; return float2(0.0); }
        float lon = atan2(w.x, -w.z);
        float cylY = w.y / max(1e-4, length(w.xz));
        float halfW = 0.36;
        float halfH = halfW / max(0.5, aspect);
        float centers[3] = { -PSVR2_WALL_ANGLE_RAD, 0.0, PSVR2_WALL_ANGLE_RAD };
        valid = false;
        for (int s = 0; s < 3; s++) {
            float dLon = lon - centers[s];
            if (fabs(dLon) <= halfW && fabs(cylY) <= halfH) {
                u = (dLon / halfW) * 0.5 + 0.5;
                v = 0.5 - (cylY / halfH) * 0.5;
                wallSlot = s;
                valid = true;
                break;
            }
        }
        if (!valid) { return float2(0.0); }
    } else {
        float lon = atan2(w.x, -w.z);
        float lat = asin(clamp(w.y, -1.0, 1.0));
        if (mode == 1) {
            // half-equirect 180°
            if (fabs(lon) > PI * 0.5) { valid = false; return float2(0.0); }
            u = lon / PI + 0.5;
        } else {
            u = lon / (2.0 * PI) + 0.5;
        }
        v = 0.5 - lat / PI;
    }
    return apply_stereo_packing(float2(u, v), stereo, eye, shift);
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

static float3 sample_video_source(texture2d<float> texY,
                                  texture2d<float> texCbCr,
                                  float2 uv,
                                  bool isBGRA,
                                  bool fullRange,
                                  bool bt2020,
                                  float sharpAmount,
                                  sampler smp) {
    float3 rgb;
    float yc;
    if (isBGRA) {
        rgb = texY.sample(smp, uv).rgb;
        yc = dot(rgb, float3(0.299, 0.587, 0.114));
    } else {
        float yv = texY.sample(smp, uv).r;
        float2 cc = texCbCr.sample(smp, uv).rg;
        yc = to_luma01(yv, fullRange);
        rgb = yuv_to_rgb(yv, cc, fullRange, bt2020);
    }

    // Sweet-spot Contrast Adaptive Sharpening on luminance only
    if (sharpAmount > 0.005) {
        float2 texel = 1.0 / float2(max(1u, texY.get_width()), max(1u, texY.get_height()));
        float yn = sample_luma01(texY, uv + float2(0.0, -texel.y), isBGRA, fullRange, smp);
        float ys = sample_luma01(texY, uv + float2(0.0,  texel.y), isBGRA, fullRange, smp);
        float ye = sample_luma01(texY, uv + float2( texel.x, 0.0), isBGRA, fullRange, smp);
        float yw = sample_luma01(texY, uv + float2(-texel.x, 0.0), isBGRA, fullRange, smp);
        float mn = min(yc, min(min(yn, ys), min(ye, yw)));
        float mx = max(yc, max(max(yn, ys), max(ye, yw)));
        float amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
        float w = amp * mix(-0.04, -0.19, saturate(sharpAmount));
        float ycSharp = clamp((yc + w * (yn + ys + ye + yw)) / (1.0 + 4.0 * w), 0.0, 1.0);
        float deltaY = clamp(ycSharp - yc, -0.22, 0.22);
        rgb = saturate(rgb + deltaY);
    }
    return rgb;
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
                        texture2d<float> wallRCbCr [[texture(8)]]) {
    constexpr sampler smp(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    bool hasVideo = uni.p4.x > 0.5;
    bool fullRange = uni.p4.y > 0.5;
    bool bt2020 = uni.p4.z > 0.5;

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

    // Green-channel undistorted tangent coordinates shared by sweet-spot focus, passthrough, and UI panel
    float2 greenTan = undistort_channel(local_x, local_y, scale[1], k3, k4, 1);
    float focusMask = 1.0 - smoothstep(0.16, 0.68, length(greenTan));
    float sharpAmount = saturate(uni.p8.z) * focusMask;

    bool chromatic = uni.p2.x > 0.5;
    int chFrom = chromatic ? 0 : 1;
    int chTo = chromatic ? 2 : 1;

    for (int ch = chFrom; ch <= chTo; ch++) {
        float2 tanXY = undistort_channel(local_x, local_y, scale[ch], k3, k4, ch);

        // Outside the render area (per-eye uv outside [0,1]) — black
        float uvx = tanXY.x * FX + cxTan;
        float uvy = tanXY.y * FY + 0.5;
        if (uvx < 0.0 || uvx > 1.0 || uvy < 0.0 || uvy > 1.0) {
            continue;
        }

        float3 dir = normalize(float3(tanXY.x / zoom, -tanXY.y * flipV / zoom, -1.0));
        float3 w = (uni.rot * float4(dir, 0.0)).xyz;
        w = normalize(w + cross(gyroW, w) * rowTime);

        // p6.y — video depth: per-eye shift, mirrored between the eyes;
        // positive pushes the scene away, zero (default) leaves it untouched
        float depthShift = stereo == 0 ? 0.0 : (eye == 0 ? uni.p6.y : -uni.p6.y);
        bool valid;
        int wallSlot;
        float2 uv = project_dir(w, mode, stereo, eye, fovRad, depthShift, aspect, valid, wallSlot);
        if (!valid) {
            continue;
        }
        float3 sampled;
        if (hasVideo) {
            if (mode == 4 && wallSlot == 0 && uni.p7.x > 0.5) {
                sampled = sample_video_source(wallLY, wallLCbCr, uv, uni.p7.z > 0.5, fullRange, bt2020, sharpAmount, smp);
            } else if (mode == 4 && wallSlot == 2 && uni.p7.y > 0.5) {
                sampled = sample_video_source(wallRY, wallRCbCr, uv, uni.p7.w > 0.5, fullRange, bt2020, sharpAmount, smp);
            } else {
                sampled = sample_video_source(videoY, videoCbCr, uv, uni.p4.w > 0.5, fullRange, bt2020, sharpAmount, smp);
            }
        } else {
            sampled = float3(0.16); // background when no file is open
        }

        if (chromatic) {
            rgb[ch] = sampled[ch];
        } else {
            rgb = sampled;
        }
    }

    // Passthrough: view from the headset's front cameras.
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

            // The 1016x1016 frame sits in a 1024-wide texture
            float u = (0.5 + r * d.x + shift) * CAM_ACTIVE_WIDTH_NORM;
            float v = 0.5 - r * d.y;
            float g = useR ? camR.sample(smp, float2(u, v)).r
                           : camL.sample(smp, float2(u, v)).r;
            float3 camRgb = float3(saturate(g * uni.p5.z));
            rgb = mix(rgb, camRgb, ptOpacity);
        } else {
            rgb = mix(rgb, float3(0.0), ptOpacity);
        }
    }

    // Control panel: anchored in space along the gaze direction at the moment it was shown
    if (uni.p2.y > 0.5) {
        float3 wDir = (uni.rot * float4(greenTan.x, -greenTan.y, -1.0, 0.0)).xyz;
        float3 pDir = (uni.panelInv * float4(wDir, 0.0)).xyz;
        if (pDir.z < -1e-3) {
            float disp = eye == 0 ? PANEL_EYE_DISP : -PANEL_EYE_DISP;
            float2 pc = uni.p3.xy;
            float2 ph = uni.p3.zw;
            float pu = (pDir.x / -pDir.z - disp - pc.x) / (2.0 * ph.x) + 0.5;
            float pv = (pDir.y / -pDir.z - pc.y) / (2.0 * ph.y) + 0.5;
            if (pu >= -PSVR2_UI_MARGIN_U && pu <= 1.0 + PSVR2_UI_MARGIN_U &&
                pv >= -PSVR2_UI_MARGIN_V && pv <= 1.0 + PSVR2_UI_MARGIN_V) {
                float2 tuv = float2(pu, 1.0 - pv);
                float4 uiC = ui.sample(smp, tuv);

                // Virtual cursor: white dot with a dark outline
                float panelAspect = ph.x / max(1e-4, ph.y);
                float2 dvec = (tuv - uni.p2.zw) * float2(panelAspect, 1.0);
                float dcur = length(dvec);
                if (dcur < 0.014) {
                    uiC = float4(1.0, 1.0, 1.0, 1.0);
                } else if (dcur < 0.020) {
                    uiC = float4(0.0, 0.0, 0.0, 1.0);
                }

                rgb = rgb * (1.0 - uiC.a) + uiC.rgb; // premultiplied alpha
            }
        }
    }

    return float4(rgb, 1.0);
}
