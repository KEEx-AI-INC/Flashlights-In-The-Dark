# Meshy production meshes

Local source assets for the Flashlights in the Dark Blender demonstration.
They are deliberately kept outside Git because the four archives and extracted
production textures are large binary source material. Their provenance and
integrity are recorded in `asset-manifest.json`.

```text
Archives/       retained ZIP packages received from Nomad-01
LightChorus/    extracted Light Chorus FBX and PBR texture set
ShadowChorus/   extracted Shadow Chorus FBX and PBR texture set
Conductor/      extracted conductor-with-baton FBX and PBR texture set
TechController/ extracted seated operator/control-station FBX and PBR texture set
```

Use `Visual-Production/Blender/Scripts/create_meshy_demo_scene.py` to build
the starter Blender file after these assets are present. The script creates a
blank stage scene and a separate, non-destructive two-singer lighting
blockout; it does not alter score, cue, or live-show assets.

Before any public use, record the Meshy license/rights decision for these
models and their textures.
