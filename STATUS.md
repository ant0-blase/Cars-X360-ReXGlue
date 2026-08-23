# Project status

## Current milestone

The Cars bring-up currently reaches native guest execution, Xenos/Vulkan
rendering, visible guest output and guest-visible controller polling in local
testing.

A bounded physical-controller run reached the existing splash/render path
without an unresolved import, invalid guest function or fatal runtime error.
The next functional work is progression beyond the splash/frontend boundary
with a complete retail asset extraction.

## Known baseline

- ReXGlue baseline: `0.10.0-dev.g398e2ba`
- Supported XEX SHA-256: `558372f9c68334cec6ed29a4416163eec896d5c7e6fe4cb93d2079a8f9cdd716`
- Documented generated function count: 18,203
- Current compatibility graphics path: Vulkan FSI + full readback resolve

## Current limitations

- `--render_target_path_vulkan=fsi` plus `--readback_resolve=full` is currently
  required for the reliable 3D path and has a significant performance cost.
- A complete extracted asset tree is required for frontend progression.
- Guest vibration through `XamInputSetState` is not yet validated.

## Next work

1. Complete/verify the extracted asset tree.
2. Progress past the splash into the frontend.
3. Profile the FSI/readback path and identify a faster correct render-target path.
4. Validate vibration and remaining input behavior.
5. Re-profile CPU hotspots once the frame loop is stable.

Local logs and captures are intentionally not committed to the repository.
