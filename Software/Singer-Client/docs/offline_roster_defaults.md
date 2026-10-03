# Bundled roster defaults

This focused change adds first-name/last-initial display names, official choir parts, and approved composition practice defaults for 59 selectable singers. The official list has 60 members; members without a practice assignment are not selectable. Existing stable IDs preserve controller identity matching. Official choir parts are distinct from composition/audio parts and physical light lanes.

Defaults work before the first controller connection. Saved individual choices survive restart and take precedence over defaults. Trusted controller roster rows override bundled metadata by stable ID; absent or invalid optional `choirVoicePart` values retain bundled values. The legacy `id`, `name`, `part` contract remains intact. Controller data is cached separately from bundled defaults.

This branch is deliberately based directly on public main. It adapts the existing identity UI only; it does not include the newer private-preview engine, transport UI, native changes, or other unpublished mobile history. End-to-end private audition was validated in the separate local candidate, not added by this narrow public patch.

No device identifiers, contact details, full surnames, private documents, local provenance, compiled apps, signing material, or audio assets are included in this change. No live routing, readiness, lighting, or distribution setting is changed.
