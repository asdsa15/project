#version 460 core

#include <flutter/runtime_effect.glsl>

uniform vec4 uSphere;               // centerX, centerY, radius, projectionZoom
uniform vec4 uCamera;               // centerLat, centerLng, cloudParallax, opacity
uniform vec4 uMapBounds;            // minLng, maxLng, minLat, maxLat (rad)
uniform vec4 uLighting;             // light xyz, cloudOpacity
uniform vec4 uFlags;                // hasCloud, detailed, reserved, reserved
uniform sampler2D uBaseTexture;
uniform sampler2D uCloudTexture;

out vec4 fragColor;

const float PI = 3.14159265358979323846;

vec3 geographicNormal(vec2 screenP) {
  vec2 q = vec2(screenP.x, -screenP.y) / uSphere.w;
  float z = sqrt(max(0.0001, 1.0 - dot(q, q)));
  float phi0 = uCamera.x;
  float lambda0 = uCamera.y;
  vec3 east = vec3(-sin(lambda0), cos(lambda0), 0.0);
  vec3 north = vec3(-sin(phi0) * cos(lambda0), -sin(phi0) * sin(lambda0), cos(phi0));
  vec3 forward = vec3(cos(phi0) * cos(lambda0), cos(phi0) * sin(lambda0), sin(phi0));
  return normalize(east * q.x + north * (-q.y) + forward * z);
}

void main() {
  vec2 point = FlutterFragCoord().xy;
  vec2 p = (point - uSphere.xy) / uSphere.z;
  float r = length(p);
  float opacity = uCamera.w;
  vec3 lightDir = normalize(uLighting.xyz);
  vec3 atmosphere = vec3(0.31, 0.66, 0.86);
  vec4 result = vec4(0.0);

  if (r > 1.0) {
    float rim = 1.0 - smoothstep(1.0, 1.16, r);
    float side = 0.35 + 0.65 * smoothstep(-0.6, 0.75, dot(normalize(vec3(p, 0.18)), lightDir));
    float alpha = rim * rim * 0.18 * side * opacity;
    result = vec4(atmosphere * alpha, alpha);
  } else {
    float nz = sqrt(max(0.0, 1.0 - r * r));
    vec3 surfaceN = normalize(vec3(p.x, -p.y, nz));
    vec3 geoN = geographicNormal(p);
    float lon = atan(geoN.y, geoN.x);
    float lat = asin(clamp(geoN.z, -1.0, 1.0));

    vec2 uv = vec2(
      (lon - uMapBounds.x) / max(0.0001, uMapBounds.y - uMapBounds.x),
      (uMapBounds.w - lat) / max(0.0001, uMapBounds.w - uMapBounds.z)
    );
    uv = clamp(uv, vec2(0.0001), vec2(0.9999));
    vec3 tex = texture(uBaseTexture, uv).rgb;

    float lightAmount = dot(surfaceN, lightDir);
    float day = smoothstep(-0.16, 0.24, lightAmount);
    float terminator = smoothstep(-0.22, 0.12, lightAmount);
    vec3 ocean = vec3(0.035, 0.105, 0.18);
    vec3 base = mix(ocean + tex * 0.72, tex * 1.08 + vec3(0.018, 0.025, 0.03), day * 0.56);
    base *= mix(0.56, 1.0, terminator);

    if (uFlags.x > 0.5) {
      vec2 cloudUv = vec2(fract((lon + PI) / (2.0 * PI) + uCamera.z), clamp(0.5 - lat / PI, 0.001, 0.999));
      vec3 cloudSample = texture(uCloudTexture, cloudUv).rgb;
      float cloud = dot(cloudSample, vec3(0.2126, 0.7152, 0.0722));
      cloud = smoothstep(0.16, 0.68, cloud) * uLighting.w;
      base = mix(base, vec3(0.68, 0.78, 0.84), cloud * mix(0.58, 0.88, day));
    }

    float fresnel = pow(1.0 - max(surfaceN.z, 0.0), 3.2);
    base += atmosphere * fresnel * (0.06 + 0.14 * day);
    float edge = smoothstep(0.0, 0.018, 1.0 - r);
    float alpha = edge * opacity;
    result = vec4(base * alpha, alpha);
  }
  fragColor = result;
}
