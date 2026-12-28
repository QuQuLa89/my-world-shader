#version 120

/*
 * my-world-shader - Refined Shadows, SSAO & God Rays
 * Designed for QuQuLa89 by Qwen
 */

uniform sampler2D colortex0;
uniform sampler2D depthtex0;
uniform mat4 gbufferProjection;
uniform mat4 gbufferProjectionInverse;
uniform mat4 gbufferModelViewInverse;
uniform vec3 cameraPosition;
uniform sampler2D shadowtex0;
uniform mat4 shadowModelView;
uniform mat4 shadowProjection;

uniform float viewWidth;
uniform float viewHeight;

uniform float frameTimeCounter; // 経過時間（秒）
uniform float rainStrength;      // 雨の強さ (0.0:晴れ ~ 1.0:雨)
uniform float sunAngle;          // 太陽・月の角度 (0.0:日の出, 0.25:正午, 0.5:日没, 0.75:真夜中)
uniform vec3 sunPosition;        // 太陽のビュー空間位置 (長さ100.0)

uniform int heldBlockLightValue;  // メインハンド光源 (0~15)
uniform int heldBlockLightValue2; // オフハンド光源 (0~15)
uniform int isEyeInWater;          // 0: 空気中, 1: 水中, 2: 溶岩中, 3: 粉雪中

uniform vec3 fogColor;                  // バニラ環境フォグ色
uniform ivec2 eyeBrightnessSmooth;      // プレイヤーの周囲光度 (x: ブロック光, y: 空の光 0~240)

varying vec2 texcoord;

// 擬似乱数ノイズ関数
float hash(vec2 p) {
    vec3 p3 = fract(vec3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// 簡易スムーズノイズ
float noise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    
    float a = hash(i);
    float b = hash(i + vec2(1.0, 0.0));
    float c = hash(i + vec2(0.0, 1.0));
    float d = hash(i + vec2(1.0, 1.0));
    
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

// ビュー空間位置の復元
vec3 getViewPos(vec2 coord, float depth) {
    vec4 ndc = vec4(coord * 2.0 - 1.0, depth * 2.0 - 1.0, 1.0);
    vec4 viewPos = gbufferProjectionInverse * ndc;
    return viewPos.xyz / viewPos.w;
}

// 画面空間微分による高精度法線復元（足元・手前ピクセルの微小面積でも破綻しない安全な正規化）
vec3 getNormal(vec3 p) {
    vec3 n = cross(dFdx(p), dFdy(p));
    float l = length(n);
    return l > 1e-6 ? (n / l) : vec3(0.0, 0.0, 1.0);
}

// 洗練されたSSAO（自己遮蔽バイアス付き）
float computeSSAO(vec2 coord, float depth, vec3 p, vec3 normal) {
    if (depth >= 0.9999) return 1.0;
    
    vec2 texel = 1.0 / vec2(viewWidth, viewHeight);
    float occlusion = 0.0;
    float radius = clamp(15.0 / length(p), 1.2, 4.0);
    
    vec2 offsets[4];
    offsets[0] = vec2( 1.0,  0.5);
    offsets[1] = vec2(-1.0, -0.5);
    offsets[2] = vec2(-0.5,  1.0);
    offsets[3] = vec2( 0.5, -1.0);
    
    for (int i = 0; i < 4; i++) {
        vec2 sampleCoord = coord + offsets[i] * texel * radius;
        float sampleDepth = texture2D(depthtex0, sampleCoord).r;
        vec3 samplePos = getViewPos(sampleCoord, sampleDepth);
        
        vec3 diff = samplePos - p;
        float d = length(diff);
        // バイアスを設けてフラットな地面の自己遮蔽（縞模様）を完全防止
        if (d > 0.06 && d < 1.0) {
            float angleFactor = dot(normal, diff) / d;
            if (angleFactor > 0.20) {
                occlusion += (angleFactor - 0.20) * (1.0 - d / 1.0);
            }
        }
    }
    
    return clamp(1.0 - (occlusion / 4.0) * 1.5, 0.35, 1.0);
}

// 安全化された薄明光線（画面反転・帯状アーティファクト防止）
float computeGodRays(vec2 coord, vec3 sunPosView) {
    // 太陽がカメラの前方にあり、かつZ値が安全であること
    if (sunPosView.z >= -2.0) return 0.0;
    
    vec4 sunClip = gbufferProjection * vec4(sunPosView, 1.0);
    if (sunClip.w <= 0.0) return 0.0; // クリップ空間の後方反転を排除
    
    vec2 sunScreen = (sunClip.xy / sunClip.w) * 0.5 + 0.5;
    
    // 太陽が画面近傍にある場合のみ描画
    if (sunScreen.x < -0.2 || sunScreen.x > 1.2 || sunScreen.y < -0.2 || sunScreen.y > 1.2) {
        return 0.0;
    }
    
    vec2 delta = (sunScreen - coord) / 8.0;
    vec2 currentCoord = coord;
    float rays = 0.0;
    
    for (int i = 0; i < 8; i++) {
        currentCoord += delta;
        float d = texture2D(depthtex0, currentCoord).r;
        if (d >= 0.9999) {
            rays += 1.0;
        }
    }
    
    float sunDist = length(sunScreen - coord);
    float falloff = clamp(1.0 - sunDist * 1.1, 0.0, 1.0);
    return (rays / 8.0) * falloff * falloff;
}

// Solas / BSL に基づく Screen Space Contact Shadows（ワールド絶対高さ判定・特異点保護・ディザー付き）
float computeScreenSpaceShadow(vec3 viewPos, vec3 lightDir, vec3 normal, vec2 coord) {
    float shadow = 1.0;
    
    // ピクセル単位のディザーによるスライス縞の根絶
    float dither = hash(coord * vec2(viewWidth, viewHeight) + fract(frameTimeCounter * 3.0));
    float traceStep = 0.08 + dither * 0.08;
    float thickness = 1.6;
    
    // 地面自身への自己衝突を防ぐ法線オフセット
    vec3 rayOrigin = viewPos + normal * 0.06;
    
    // 水平距離と高さの比較に使う基準ワールド座標
    vec3 originWorldPos = (gbufferModelViewInverse * vec4(viewPos, 1.0)).xyz;
    
    for (int i = 0; i < 22; i++) {
        vec3 rayPos = rayOrigin + lightDir * traceStep;
        
        // カメラ背後への突き抜け・反転特異点を防ぐ安全防壁（Near Plane 近傍保護）
        if (rayPos.z >= -0.3) break;
        
        vec4 projPos = gbufferProjection * vec4(rayPos, 1.0);
        if (projPos.w <= 0.0) break;
        
        vec3 screenPos = projPos.xyz / projPos.w * 0.5 + 0.5;
        
        if (screenPos.x < 0.0 || screenPos.x > 1.0 || 
            screenPos.y < 0.0 || screenPos.y > 1.0 || 
            screenPos.z < 0.0 || screenPos.z > 1.0) {
            break;
        }
        
        // 画面端に近づいた時のフェードアウト
        vec2 edgeDist = min(screenPos.xy, 1.0 - screenPos.xy);
        float edgeFade = smoothstep(0.0, 0.08, min(edgeDist.x, edgeDist.y));
        
        float sampledDepth = texture2D(depthtex0, screenPos.xy).r;
        vec3 sampledPos = getViewPos(screenPos.xy, sampledDepth);
        
        // Exclude first-person hand/arm geometry (objects within 75cm of the camera) from casting detached shadows
        if (sampledPos.z >= -0.75) continue;
        
        vec3 sampledWorldPos = (gbufferModelViewInverse * vec4(sampledPos, 1.0)).xyz;

        // XZ平面の水平距離と高さの差で近傍の自己遮蔽を抑制
        float horizDist = length(sampledWorldPos.xz - originWorldPos.xz);
        if (horizDist > 0.35 && (sampledWorldPos.y - originWorldPos.y > 0.25)) {
            float zDelta = -rayPos.z - (-sampledPos.z);
            if (zDelta > 0.04 && zDelta < thickness) {
                float hitFactor = smoothstep(0.04, 0.25, zDelta) * (1.0 - smoothstep(thickness, thickness + 0.5, zDelta));
                shadow *= 1.0 - (hitFactor * edgeFade);
                if (shadow < 0.01) break;
            }
        }
        traceStep *= 1.22;
    }
    
    return clamp(shadow, 0.0, 1.0);
}

void main() {
    vec2 centeredCoord = texcoord - vec2(0.5);
    float dist = length(centeredCoord);

    // 1. 微細な色収差（Chromatic Aberration）
    float aberration = dist * 0.005;
    float r = texture2D(colortex0, texcoord + vec2(aberration, 0.0)).r;
    vec4 centerTex = texture2D(colortex0, texcoord);
    float g = centerTex.g;
    float rawAlpha = centerTex.a;
    float b = texture2D(colortex0, texcoord - vec2(aberration, 0.0)).b;
    vec3 color = vec3(r, g, b);

    // 2. 深度と位置の復元および法線計算（微分ダイバージェンス防止のため無条件領域で実行）
    float depth = texture2D(depthtex0, texcoord).r;
    vec3 viewPos = getViewPos(texcoord, depth);
    vec3 normal = getNormal(viewPos);
    float linearDist = length(viewPos);
    bool isSky = (depth >= 0.9999);
    bool isLava = !isSky && (abs(rawAlpha - 0.85) < 0.025) && (centerTex.r > centerTex.b + 0.12) && (centerTex.r > 0.10);

    // 3. 昼夜・地下の光度連動
    float sunHeight = sin(sunAngle * 6.2831853);
    float daylight = clamp(sunHeight * 2.5, 0.0, 1.0);
    float skyExposure = float(eyeBrightnessSmooth.y) / 240.0;
    float naturalLight = skyExposure * daylight;
    float envBrightness = clamp(naturalLight, 0.035, 1.0);

    // 4. 自然で重厚な影と光（指向性陰影 & SSAO）
    if (!isSky && !isLava) {
        vec3 lightDir = normalize(sunHeight >= 0.0 ? sunPosition : -sunPosition);
        
        // 緩やかでリアルな指向性陰影（極端な階調跳びを排除）
        float NdotL = dot(normal, lightDir);
        float sss = computeScreenSpaceShadow(viewPos, lightDir, normal, texcoord);
        float directDiffuse = clamp(NdotL * 0.5 + 0.5, 0.0, 1.0) * mix(0.35, 1.0, sss);
        directDiffuse = mix(0.70, 1.15, directDiffuse * envBrightness);
        
        // 角や隙間の自然なオクルージョン影
        float ssao = computeSSAO(texcoord, depth, viewPos, normal);
        
        color *= directDiffuse * ssao;
    }
    // 4.5 Natural muted dark-crimson lava emission
    if (isLava) {
        vec3 worldPos = (gbufferModelViewInverse * vec4(viewPos, 1.0)).xyz + cameraPosition;
        
        // Gentle bubbling pulsation
        float boilWave1 = sin(frameTimeCounter * 1.8 + dot(worldPos.xz, vec2(1.2, 0.9))) * 0.06;
        float boilWave2 = cos(frameTimeCounter * 3.1 + dot(worldPos.xz, vec2(-0.8, 1.3))) * 0.03;
        float boilPulse = 1.0 + boilWave1 + boilWave2;
        
        // Convert yellow vanilla lava into deep dark-crimson without metallic overwrites
        vec3 deepCrimson = vec3(color.r * 1.12, color.g * 0.62, color.b * 0.18);
        deepCrimson = pow(max(deepCrimson, vec3(1e-6)), vec3(1.25));
        
        // Subtle ember glow in hotter crevices
        float lavaLum = dot(color, vec3(0.299, 0.587, 0.114));
        vec3 emberGlow = vec3(0.22, 0.05, 0.01) * smoothstep(0.35, 0.75, lavaLum);
        
        color = (deepCrimson + emberGlow) * (1.05 * boilPulse);
    }

    // 5. 手持ち光源システム（動的ライト: Dynamic Handheld Light）
    int heldLight = max(heldBlockLightValue, heldBlockLightValue2);
    vec3 dynamicLight = vec3(0.0);
    float torchInFog = 0.0;

    if (heldLight > 0) {
        float flicker = 1.0 + (noise(vec2(frameTimeCounter * 7.5, 1.23)) - 0.5) * 0.14;
        float maxRange = float(heldLight) * 0.85; 
        float lightIntensity = clamp(1.0 - (linearDist / maxRange), 0.0, 1.0);
        lightIntensity = lightIntensity * lightIntensity * flicker;
        vec3 torchWarmth = vec3(1.0, 0.72, 0.40);

        if (!isSky && !isLava) {
            dynamicLight = color * torchWarmth * (lightIntensity * 1.5);
        }
        torchInFog = lightIntensity * 0.4;
    }

    // 6. 薄明光線（安全化された光条 / God Rays）
    float godRays = 0.0;
    if (daylight > 0.15 && rainStrength < 0.7 && isEyeInWater == 0) {
        godRays = computeGodRays(texcoord, sunPosition) * daylight * (1.0 - rainStrength * 0.7) * 0.28;
    }
    vec3 godRayColor = vec3(0.85, 0.90, 0.96) * godRays;

    // 7. 環境に応じた霧（水中 / 溶岩中 / 粉雪中 / 地上: 昼夜・洞窟連動型フォグ）
    vec3 currentFog;
    float fogStart;
    float baseDensity;

    if (isEyeInWater == 1) {
        // 水中: 周囲の明るさに応じた深い青緑色の霧
        vec3 shallowWaterFog = vec3(0.02, 0.08, 0.10) * envBrightness;
        vec3 deepWaterFog    = vec3(0.003, 0.015, 0.022);
        currentFog = mix(deepWaterFog, shallowWaterFog, envBrightness);
        fogStart = 1.0;
        baseDensity = 0.065; // 水中の視界を制限する霧の密度

        // 距離に応じた色の吸収と全体の暗化
        color.r *= exp(-linearDist * 0.10);
        color.g *= exp(-linearDist * 0.04);
        color.b *= exp(-linearDist * 0.025);
        color *= 0.65;
    } else if (isEyeInWater == 2) {
        // 溶岩中: 至近距離高密度の溶岩赤橙フォグ
        currentFog = vec3(0.75, 0.22, 0.04);
        fogStart = 0.25;
        baseDensity = 1.8;
    } else if (isEyeInWater == 3) {
        // 粉雪中: 至近距離高密度の粉雪白灰フォグ
        vec3 daySnowFog  = vec3(0.70, 0.75, 0.80);
        vec3 darkSnowFog = vec3(0.18, 0.20, 0.23);
        currentFog = mix(darkSnowFog, daySnowFog, envBrightness);
        fogStart = 0.25;
        baseDensity = 1.5;
    } else {
        // 地上: 昼夜・洞窟に連動した霧
        vec3 dayFogColor = vec3(0.40, 0.44, 0.48);
        vec3 darkFogColor = vec3(0.012, 0.016, 0.022);
        currentFog = mix(darkFogColor, dayFogColor, envBrightness);
        fogStart = 16.0;
        baseDensity = 0.020 + rainStrength * 0.028;
    }
    
    if (heldLight > 0) {
        currentFog += vec3(1.0, 0.65, 0.35) * torchInFog;
    }

    // 煙の微小な揺らぎ
    vec2 mistCoord = texcoord * 2.5 + vec2(frameTimeCounter * 0.02, frameTimeCounter * 0.01);
    float mist = (noise(mistCoord) - 0.5) * 0.12 * envBrightness;

    float fogDist = max(0.0, linearDist - fogStart);
    float fogFactor = 1.0 - exp(-baseDensity * fogDist);

    if (isSky) {
        if (isEyeInWater == 2 || isEyeInWater == 3) {
            fogFactor = 1.0;
        } else {
            fogFactor = (isEyeInWater == 1) ? 0.98 : (0.88 + rainStrength * 0.10);
        }
    }

    fogFactor = clamp(fogFactor + mist * (1.0 - exp(-0.02 * fogDist)), 0.0, 1.0);

    // Fog and god rays blending with lava glow
    float effectiveFog = (isLava && isEyeInWater != 2 && isEyeInWater != 3) ? (fogFactor * 0.82) : fogFactor;
    color = mix(color + dynamicLight, currentFog, effectiveFog) + godRayColor;

    // 8. 輝度算出 & 彩度調整
    float lum = dot(color, vec3(0.299, 0.587, 0.114));
    float localSaturation = 0.30;
    if (heldLight > 0 && !isSky) {
        float warmArea = clamp(1.0 - (linearDist / 8.0), 0.0, 1.0);
        localSaturation += warmArea * 0.22;
    }
    if (!isLava) {
        color = mix(vec3(lum), color, clamp(localSaturation, 0.0, 1.0));
    }

    // 9. 寒色・鉛色のトーン補正 & 暗所引き締め
    if (!isLava) {
        color *= vec3(0.80, 0.86, 0.94) * mix(0.70, 1.0, envBrightness);
    }

    // 10. 周辺減光（Vignette）
    float vignette = 1.0 - smoothstep(0.55, 0.98, dist);
    color *= vignette;

    // 11. 蠢くフィルムグレイン（映画的ノイズ）
    float grain = (hash(texcoord * 1000.0 + fract(frameTimeCounter * 12.0)) - 0.5) * 0.05;
    color += grain;

    // 12. 息づく世界（微細な明滅パルス）
    float pulse = 1.0 + sin(frameTimeCounter * 1.5) * 0.015;
    color *= pulse;

    gl_FragColor = vec4(clamp(color, 0.0, 1.0), 1.0);
}
