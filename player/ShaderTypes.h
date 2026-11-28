#ifndef SHADER_TYPES_H
#define SHADER_TYPES_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#else
#include <simd/simd.h>
typedef simd_float4x4 float4x4;
typedef simd_float4 float4;
#endif

// Shared optical / UI / multi-wall constants between Swift and Metal.
#define PSVR2_UI_MARGIN_U 0.035f
#define PSVR2_UI_MARGIN_V 0.10f
#define PSVR2_WALL_ANGLE_RAD 0.84f
#define PSVR2_WALL_FALLOFF_RAD 0.72f

// Per-source flags packed into p7.z (wallLeft) and p7.w (wallRight)
#define PSVR2_VIDFLAG_BGRA      1
#define PSVR2_VIDFLAG_FULLRANGE 2
#define PSVR2_VIDFLAG_BT2020    4
#define PSVR2_VIDFLAG_TF_PQ     8
#define PSVR2_VIDFLAG_TF_HLG    16

struct ShaderUniforms {
    float4x4 rot;
    float4x4 panelInv; // world -> panel space (gaze anchor at the moment it was shown)
    float4 calibL;     // k1, k2, k3, k4 of the left eye
    float4 calibR;
    float4 p0;         // mode, stereo, fisheyeFovRad, flipV
    float4 p1;         // gyro in world axes (xyz) + scanout duration (w), seconds
    float4 p2;         // x: chromatic, y: UI panel alpha (0..1), zw: cursor (panel texture uv)
    float4 p3;         // panel in tan space: center (xy), half-sizes (zw)
    float4 p4;         // x: has video, y: full-range YUV, z: BT.2020, w: BGRA frame
    float4 p5;         // x: passthrough on, y: camera FOV (rad), z: brightness, w: camera mode
    float4 p6;         // x: camera convergence, y: video stereo depth, z: digital zoom, w: cinema aspect
    float4 p7;         // x: has wall left, y: has wall right, z: wall left flags, w: wall right flags
    float4 p8;         // x: passthrough zoom, y: passthrough opacity (0..1), z: sweet-spot CAS sharpness (0..1), w: transfer func (0=SDR,1=PQ,2=HLG)
    float4 p9;         // x: blackLevel (OLED Mura Guard 0..0.06), y: gamma (0.75..1.35), z: saturation (0.5..1.5), w: ambilight (0..1)
    float4 p10;        // x: wallLeft aspect, y: wallRight aspect, z: wallLeft stereo, w: wallRight stereo
    float4 p11;        // x: UI panelEyeDisp (vergence), yzw: reserved
};

#endif
