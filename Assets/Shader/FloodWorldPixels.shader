Shader "Hidden/Flood/WorldPixels"
{
    SubShader
    {
        Tags { "RenderPipeline"="UniversalPipeline" }
        ZWrite Off
        Pass
        {
            Name "Water coverage"
            ZTest LEqual
            Cull Off
            HLSLPROGRAM
            #pragma vertex WaterVert
            #pragma fragment WaterFrag
            #pragma multi_compile_instancing
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Core.hlsl"
            struct Attributes { float3 positionOS : POSITION; UNITY_VERTEX_INPUT_INSTANCE_ID };
            float4 WaterVert(Attributes v) : SV_POSITION
            {
                UNITY_SETUP_INSTANCE_ID(v);
                return TransformObjectToHClip(v.positionOS);
            }
            half4 WaterFrag() : SV_Target { return 1; }
            ENDHLSL
        }

        Pass
        {
            Name "World pixels"
            Cull Off
            ZTest Always
            HLSLPROGRAM
            #pragma target 3.5
            #pragma vertex Vert
            #pragma fragment Frag
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Core.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/DeclareDepthTexture.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/DeclareNormalsTexture.hlsl"
            #include "Packages/com.unity.render-pipelines.core/Runtime/Utilities/Blit.hlsl"
            TEXTURE2D_X(_FloodWaterMask);
            float4 _Grid, _Edges, _Grade, _Ink, _Highlight, _ShadowTint;

            float EyeDepth(float2 uv)
            {
                float z = SampleSceneDepth(uv);
                return unity_OrthoParams.w > 0.5 ? LinearDepthToEyeDepth(z) : LinearEyeDepth(z, _ZBufferParams);
            }

            float Water(float2 uv)
            {
                return SAMPLE_TEXTURE2D_X_LOD(_FloodWaterMask, sampler_PointClamp, uv, 0).r;
            }

            float4 ReadColor(float2 uv)
            {
                return SAMPLE_TEXTURE2D_X_LOD(_BlitTexture, sampler_PointClamp, uv, 0);
            }

            // Every pass samples the same source texel for a grid cell. Clamp the
            // cell first so partial blocks at the viewport edges have one centre.
            float2 CellUV(float2 cell, float2 size)
            {
                cell = clamp(cell, 0, ceil(size / _Grid.x) - 1);
                float2 texel = cell * _Grid.x + floor(_Grid.x * 0.5);
                return (min(texel, size - 1) + 0.5) / size;
            }

            // A thin bevel can intersect just the centre texel on alternating
            // blocks. Use the median of five samples to reject these outliers
            // without averaging a dark pane and a light frame into grey.
            void OrderByLight(inout float3 a, inout float3 b)
            {
                bool swapPair = Luminance(a) > Luminance(b);
                float3 low = swapPair ? b : a;
                b = swapPair ? a : b;
                a = low;
            }

            float3 BlockColor(float2 center, float2 size, float3 middle)
            {
                if (_Grid.x < 3) return middle;
                float2 d = floor(_Grid.x / 3.0) / size;
                float3 a = ReadColor(center - d).rgb;
                float3 b = ReadColor(center + d).rgb;
                float3 c = ReadColor(center + float2(-d.x, d.y)).rgb;
                float3 e = ReadColor(center + float2(d.x, -d.y)).rgb;
                OrderByLight(a, b);
                OrderByLight(c, e);
                OrderByLight(a, c);
                OrderByLight(b, e);
                // a and e are now the extremes of the four outer samples.
                OrderByLight(b, c);
                OrderByLight(b, middle);
                OrderByLight(middle, c);
                return middle;
            }

            float3 Grade(float3 c, uint2 cell)
            {
                float shade = 1.0 - smoothstep(0.02, 0.4, Luminance(c));
                c *= lerp(1.0.xxx, _ShadowTint.rgb, shade * _Grade.z);
                if (_Grade.x < 1) return c;
                // One ordered dither value per block. Keep bright HDR highlights for bloom.
                static const float bayer[16] = {0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5};
                float noise = (bayer[(cell.x & 3u) + 4u * (cell.y & 3u)] - 7.5) / 16.0;
                float steps = max(1, _Grade.x - 1);
                float3 encoded = sqrt(saturate(c));
                float3 q = saturate(floor(encoded * steps + 0.5 + noise * _Grade.y) / steps);
                return q * q + max(0, c - 1);
            }

            float4 Frag(Varyings input) : SV_Target
            {
                UNITY_SETUP_STEREO_EYE_INDEX_POST_VERTEX(input);
                float2 uv = input.texcoord;
                float2 size = _ScaledScreenParams.xy;
                float2 cell = floor(uv * size / _Grid.x);
                float2 center = CellUV(cell, size);
                float water = Water(center);
                // Native-resolution water is the sole exception to the grid.
                if (_Grid.w < 0.5 && (water > 0.5 || Water(uv) > 0.5))
                    return ReadColor(uv);
                float4 src = ReadColor(center);
                // Transparent water has no normals of its own. Suppress hidden outlines below it.
                if (water > 0.5) return float4(Grade(src.rgb, (uint2)cell), src.a);
                src.rgb = BlockColor(center, size, src.rgb);
                float z = EyeDepth(center);
                float3 normal = SampleSceneNormals(center);
                float depthLimit = lerp(0.12, 0.005, _Grid.z);
                float normalLimit = lerp(0.85, 0.04, _Grid.z);
                float silhouette = 0, crease = 0, painted = 0, highlight = 0;
                float luma = Luminance(src.rgb);
                // Compare perceptual brightness so a painted door still has a
                // contour in shadow. The darker cell owns the line, never both.
                float brightness = sqrt(max(luma, 0));
                float paintLimit = lerp(0.22, 0.07, _Grid.z);
                float3 darkest = 65504.0.xxx, secondDarkest = darkest;
                static const float2 dirs[4] = {float2(-1,0),float2(1,0),float2(0,-1),float2(0,1)};
                [unroll] for (int i=0; i<4; ++i)
                {
                    float2 p = CellUV(cell + dirs[i] * _Grid.y, size);
                    float dz = (EyeDepth(p) - z) / max(z, 0.01);
                    float border = max(Water(p), smoothstep(depthLimit, depthLimit * 2, dz));
                    silhouette = max(silhouette, border);
                    float3 other = SampleSceneNormals(p);
                    float bend = 0.5 * dot(normal - other, normal - other);
                    float edge = smoothstep(normalLimit, normalLimit + 0.15, bend) *
                                 (1 - smoothstep(depthLimit, depthLimit * 2, abs(dz))) * (1 - border);
                    // Put ink on just one face of a crease. Drawing both sides
                    // swallows narrow frames and the dividers between panes.
                    float facing = dot(normal - other, float3(0.35, 0.85, 0.4));
                    crease = max(crease, edge * step(facing, 0));
                    highlight = max(highlight, edge * saturate(facing));
                    float3 adjacent = ReadColor(p).rgb;
                    float contrast = sqrt(max(Luminance(adjacent), 0)) - brightness;
                    float paintEdge = smoothstep(paintLimit, paintLimit + 0.07, contrast);
                    // Exclude sky, water and unrelated geometry behind the edge.
                    painted = max(painted, paintEdge * (1 - border) *
                        (1 - smoothstep(depthLimit, depthLimit * 2, abs(dz))));
                    OrderByLight(darkest, adjacent);
                    OrderByLight(secondDarkest, adjacent);
                }
                // Narrow side faces can still leave isolated dark flecks. Keep
                // connected strokes and never spread colours across silhouettes.
                if (_Grid.x >= 3 && _Grid.y == 1 && silhouette == 0 &&
                    Luminance(secondDarkest) > luma * 2.0 + 0.055)
                {
                    src.rgb = secondDarkest;
                    crease = 0;
                    painted = 0;
                    highlight = 0;
                }
                float3 color = Grade(src.rgb, (uint2)cell);
                float ink = max(silhouette, max(crease * _Edges.y, painted * _Edges.w));
                color = lerp(color, _Ink.rgb, ink * _Edges.x);
                color = lerp(color, _Highlight.rgb, highlight * _Edges.z * (1 - silhouette));
                return float4(color, src.a);
            }
            ENDHLSL
        }
    }
}
