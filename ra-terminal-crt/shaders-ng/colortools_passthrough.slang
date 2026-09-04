#version 450
// Replacement for colortools_and_ntsc_pass.slang.
// Drops NTSC simulation (vNTSC_weights array varying causes wgpu reflect error).
// Only does gamma decode so downstream passes receive linear-light values.
#include "config.inc"
#include "includes/functions.include.slang"

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) noperspective out vec2 vTexCoord;
void main() {
    gl_Position = global.MVP * Position;
    vTexCoord = TexCoord;
}

#pragma stage fragment
layout(location = 0) noperspective in vec2 vTexCoord;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 1) uniform sampler2D Source;

void main() {
    vec3 col = texture(Source, vTexCoord).rgb;
    // Gamma decode: match what koko's colortools does for downstream passes
    if (DO_CCORRECTION > 0.5)
        col = pow(max(col, vec3(0.0)), vec3(IN_GLOW_GAMMA));
    // alpha = 1.0: downstream passes read .a for waterfall; 1.0 = waterfall inactive
    FragColor = vec4(col, 1.0);
}
