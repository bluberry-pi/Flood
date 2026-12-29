using System.Collections.Generic;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using UnityEngine.Rendering.RenderGraphModule;
using UnityEngine.Rendering.Universal;

// Draw the world normally, including refraction, before sampling it on a pixel grid.
public sealed class FloodWorldPixels : ScriptableRendererFeature
{
    [SerializeField, HideInInspector] Shader shader;
    [Header("Pixel grid")]
    [SerializeField, Range(1, 12)] int pixelSize = 3;
    [SerializeField] bool includeWater = true;
    [SerializeField] bool showInSceneView = true;

    [Header("Outlines")]
    [Tooltip("Outline width in whole pixel blocks. One block keeps narrow window frames readable.")]
    [SerializeField, Range(1, 8)] int outlineWidth = 1;
    [SerializeField, ColorUsage(true)] Color outlineColor = new Color(0.06f, 0.09f, 0.15f, 0.85f);
    [Tooltip("Higher values detect smaller changes in depth, surface direction and brightness.")]
    [SerializeField, Range(0, 1)] float edgeSensitivity = 0.65f;
    [SerializeField, Range(0, 1)] float internalEdges = 0.3f;
    [SerializeField, ColorUsage(true)] Color highlightColor = new Color(1, 0.9f, 0.7f, 0.1f);
    [Tooltip("Detect painted details such as windows. Also picks up texture and shadow contrast.")]
    [SerializeField, Range(0, 1)] float textureEdges = 0.45f;

    [Header("Colour")]
    [Tooltip("Zero keeps the original colours. Otherwise this is the number of levels per channel.")]
    [SerializeField, Range(0, 64)] int colorLevels = 0;
    [Tooltip("Ordered dithering is applied only when colour levels are enabled.")]
    [SerializeField, Range(0, 1)] float dithering = 0;
    [SerializeField, ColorUsage(true)] Color shadowTint = new Color(0.35f, 0.5f, 0.8f, 0);

    Material material;
    WorldPass pass;

    public override void Create()
    {
        CoreUtils.Destroy(material);
        if (!shader) shader = Shader.Find("Hidden/Flood/WorldPixels");
        material = shader ? CoreUtils.CreateEngineMaterial(shader) : null;
        pass = new WorldPass(this);
    }

    protected override void Dispose(bool disposing) => CoreUtils.Destroy(material);

    public override void AddRenderPasses(ScriptableRenderer renderer, ref RenderingData data)
    {
        var camera = data.cameraData;
        if (!material || camera.renderType == CameraRenderType.Overlay) return;
        if (camera.cameraType == CameraType.Game ||
            (showInSceneView && camera.cameraType == CameraType.SceneView))
            renderer.EnqueuePass(pass);
    }

    sealed class WorldPass : ScriptableRenderPass
    {
        // Keep the default light layer too. This extra bit only tags visible water for the mask.
        const uint WaterBit = 1u << 7;
        readonly FloodWorldPixels settings;
        readonly MaterialPropertyBlock properties = new MaterialPropertyBlock();
        readonly List<ShaderTagId> tags = new List<ShaderTagId>
        {
            new ShaderTagId("UniversalForward"), new ShaderTagId("UniversalForwardOnly"),
            new ShaderTagId("SRPDefaultUnlit")
        };

        public WorldPass(FloodWorldPixels owner)
        {
            settings = owner;
            renderPassEvent = RenderPassEvent.BeforeRenderingPostProcessing;
            requiresIntermediateTexture = true;
            ConfigureInput(ScriptableRenderPassInput.Depth | ScriptableRenderPassInput.Normal);
        }

        sealed class MaskData { public RendererListHandle list; }
        sealed class DrawData
        {
            public TextureHandle source, mask;
            public WorldPass pass;
        }

        public override void RecordRenderGraph(RenderGraph graph, ContextContainer frame)
        {
            var resources = frame.Get<UniversalResourceData>();
            if (resources.isActiveTargetBackBuffer || !resources.cameraNormalsTexture.IsValid()
                || !resources.cameraDepthTexture.IsValid()) return;
            var source = resources.activeColorTexture;
            var desc = graph.GetTextureDesc(source);
            desc.name = "Flood world pixels";
            desc.clearBuffer = false;
            var output = graph.CreateTexture(desc);
            desc.name = "Flood visible water";
            desc.format = GraphicsFormat.R8_UNorm;
            desc.clearBuffer = true;
            desc.clearColor = Color.black;
            var mask = graph.CreateTexture(desc);
            var render = frame.Get<UniversalRenderingData>();
            var draw = CreateDrawingSettings(tags, render, frame.Get<UniversalCameraData>(),
                frame.Get<UniversalLightData>(), SortingCriteria.CommonTransparent);
            draw.overrideMaterial = settings.material;
            draw.overrideMaterialPassIndex = 0;
            var filter = new FilteringSettings(RenderQueueRange.transparent, -1, WaterBit);
            using (var builder = graph.AddRasterRenderPass<MaskData>("Flood water mask", out var data))
            {
                data.list = graph.CreateRendererList(new RendererListParams(render.cullResults, draw, filter));
                builder.UseRendererList(data.list);
                builder.SetRenderAttachment(mask, 0);
                builder.SetRenderAttachmentDepth(resources.activeDepthTexture, AccessFlags.Read);
                builder.SetRenderFunc(static (MaskData d, RasterGraphContext ctx) => ctx.cmd.DrawRendererList(d.list));
            }

            using (var builder = graph.AddRasterRenderPass<DrawData>("Flood world pixels", out var data))
            {
                data.source = source;
                data.mask = mask;
                data.pass = this;
                builder.UseTexture(source);
                builder.UseTexture(mask);
                builder.UseTexture(resources.cameraDepthTexture);
                builder.UseTexture(resources.cameraNormalsTexture);
                builder.SetRenderAttachment(output, 0, AccessFlags.Write);
                builder.SetRenderFunc(static (DrawData d, RasterGraphContext ctx) => d.pass.Draw(d, ctx));
            }
            resources.cameraColor = output;
        }

        void Draw(DrawData data, RasterGraphContext ctx)
        {
            var s = settings;
            properties.Clear();
            properties.SetTexture("_BlitTexture", (Texture)data.source);
            properties.SetTexture("_FloodWaterMask", (Texture)data.mask);
            properties.SetVector("_BlitScaleBias", new Vector4(1, 1, 0, 0));
            properties.SetVector("_Grid", new Vector4(s.pixelSize, s.outlineWidth, s.edgeSensitivity, s.includeWater ? 1 : 0));
            properties.SetVector("_Edges", new Vector4(s.outlineColor.a, s.internalEdges, s.highlightColor.a, s.textureEdges));
            properties.SetVector("_Grade", new Vector4(s.colorLevels, s.dithering, s.shadowTint.a, 0));
            properties.SetColor("_Ink", s.outlineColor);
            properties.SetColor("_Highlight", s.highlightColor);
            properties.SetColor("_ShadowTint", s.shadowTint);
            ctx.cmd.DrawProcedural(Matrix4x4.identity, s.material, 1, MeshTopology.Triangles, 3, 1, properties);
        }
    }
}
