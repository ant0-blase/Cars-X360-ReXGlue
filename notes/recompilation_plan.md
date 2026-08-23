# Cars Xbox 360 ReXGlue bring-up plan

## Known binary facts

- XEX image base: `0x82000000`
- Entry point: `0x8210D438`
- Entry RVA: `0x0010D438`
- Title ID: `0x545107EA`
- Media ID: `0x5A9FC4C4`
- Internal executable name: `CarsX360_release_ltcg.exe`
- Imported system modules: `xam.xex`, `xboxkrnl.exe`
- XEX file format reports encryption type `1`, compression type `1`

Static library tags found in the XEX include `XAPILIB`, `D3DX9`, `XGRAPHC`,
`XBOXKRNL`, `LIBCPMT`, `XONLINE`, `XMP`, `D3D9LTCG`, `XAUDLTCG` and `X3DAUDL`.

## Bring-up workflow

### 1. Prepare the supported game image

Place the exact supported `Default.xex` under `game/`. `build.sh` validates its
SHA-256 before codegen so generated code cannot silently drift to a different
revision.

### 2. Prepare ReXGlue

Use an existing coherent ReXGlue 0.10 installation:

```bash
./build.sh --sdk-prefix /path/to/rexglue/prefix
```

or bootstrap the pinned SDK revision locally:

```bash
./build.sh --bootstrap-sdk
```

The bootstrap lives under `.deps/` and is intentionally excluded from Git.

### 3. Generate and build

The root build script runs stamp-aware ReXGlue codegen before the first CMake
configure and then builds the native host:

```bash
./build.sh
```

Generated translation units stay under `recomp/generated/default/` and are not
committed.

### 4. Function-boundary cleanup

When the runtime reaches an unregistered indirect PPC target, capture it with
`./gdb.sh`, prove the exact boundary against this XEX and add only the narrow
range to `recomp/cars_x360_manifest.toml`.

Do not copy boundaries from another title or use oversized guesses that overlap
adjacent functions.

### 5. Kernel/XAM behavior

Classify observed `xboxkrnl.exe` and `xam.xex` calls into:

- runtime behavior already demonstrated as sufficient;
- partial behavior requiring fidelity work;
- explicit stubs;
- title-critical functions that require implementation.

Do not treat symbol registration alone as proof that an API is implemented.

### 6. Filesystem and assets

Preserve the extracted disc layout under `game/`. The current launcher expects
`AppStart/`, `Audio/`, `Res/` and `Shaders/`

### 7. Graphics

The current known-working compatibility path is:

```text
--render_target_path_vulkan=fsi
--readback_resolve=full
```

This produces the reliable 3D path in the current bring-up but has a significant
performance cost. Keep correctness as the baseline, then profile and remove the
expensive fallback only when a faster render-target path produces equivalent
output.

### 8. Audio and input

Controller polling is already visible to the guest on the tested path. Continue
with vibration and remaining edge cases after frontend progression is stable.
Audio should remain decoupled from graphics/performance experiments where
possible.

## Milestones

1. Codegen completes for the exact supported XEX.
2. Native executable links and stages with the matching runtime/plugin.
3. Guest entry point executes without an invalid PPC target.
4. Visible guest output is produced through the Xenos/Vulkan path.
5. Frontend renders and accepts input.
6. In-game scene reaches a stable frame loop.
7. Audio/input/save behavior is validated.
8. The compatibility render path is profiled and optimized without regressing output.
