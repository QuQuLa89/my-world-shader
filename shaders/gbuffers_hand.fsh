#version 120

uniform sampler2D texture;
uniform sampler2D lightmap;

varying vec4 color;
varying vec2 texcoord;
varying vec2 lmcoord;

void main() {
    vec4 texColor = texture2D(texture, texcoord) * color;
    if (texColor.a < 0.1) discard;
    
    // Apply vanilla lightmap
    vec4 light = texture2D(lightmap, lmcoord);
    texColor.rgb *= light.rgb;
    
    gl_FragColor = vec4(texColor.rgb, texColor.a);
}
