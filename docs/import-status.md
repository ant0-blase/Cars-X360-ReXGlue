# Xbox 360 import status — Cars

This document records only behavior demonstrated by generated code and local
runtime evidence. A symbol being registered by the runtime does not imply that
its full Xbox 360 semantics are implemented.

The generated code references 160 imported symbols: 36 from the XAM/network
family and 124 from kernel/CRT/audio/GPU families. They are routed through the
ReXGlue 0.10 runtime when the module is registered.

| Area | Status | Observation |
|---|---|---|
| Virtual/physical memory (`Nt*VirtualMemory`, `Mm*`) | PARTIAL | Sufficient for the observed guest arena mapping and boot path; complete coverage has not been audited. |
| Threads, TLS, events, waits and locks (`Ex*`, `Ke*`, `Kf*`, `Rtl*`) | PARTIAL | Guest, GPU and audio threads are active; edge/error paths are not fully validated. |
| Files/VFS (`NtCreateFile`, `NtReadFile`, directories, volumes) | PARTIAL | Game-root access works; missing retail assets still affect progression. |
| XEX/module loading (`Xex*`, `RtlImageXexHeaderField`) | IMPLEMENTED | The main XEX is loaded and the guest entrypoint executes. |
| Video/GPU (`Vd*`, `XGetVideoMode`) | PARTIAL | Initialization, render targets, pipelines, draws and presents have been observed; visible 1280x720 guest output has been captured locally, but full frontend progression is not yet complete. |
| Audio/XMA (`XAudio*`, `XMA*`) | PARTIAL | The SDL audio client registers and frames are submitted; audible correctness has not been fully validated. |
| Input (`XamInputGetCapabilities/GetState/SetState`) | PARTIAL | A physical Xbox controller is detected as player 0 and guest `GetCapabilities`/`GetState` calls have been observed. `SetState`/vibration remains unverified. |
| Signature/volume (`XeKeysConsolePrivateKeySign`, `IoDismountVolumeByFileHandle`) | STUBBED | Exercised boot paths reach runtime stubs; no claim is made for full hardware/cryptographic semantics. |
| User/profile/language (`XamUser*`, `XGetLanguage/Region`) | NOT HIT | Present in generated imports; no meaningful Cars-specific runtime hit has been documented. |
| Content/storage/achievements (`XamContent*`, enumerators) | NOT HIT | Registered, but boot behavior has not been demonstrated. |
| UI/notifications/tasks (`XamShow*`, `XamNotify*`, `XamTask*`) | PARTIAL | `XamNotifyCreateListener` is exercised and returns a handle; remaining UI/task paths are not proven. |
| Network/messages (`NetDll_*`, `XMsg*`) | NOT HIT | No boot dependency has been demonstrated yet. |
| Remaining STFS/crypto (`Stfs*`, `XeCryptSha`) | NOT HIT | Routes exist, but semantics and call paths are not validated. |

## Current blockers and limitations

- The most recent stable local run did not show an unresolved import, invalid
  PPC target or fatal runtime error in the observed splash path. The narrow
  LTCG boundaries currently present in `cars_x360_manifest.toml` were derived
  from the supported XEX.
- A complete retail extraction is still important for progression. 
- Host-to-guest controller polling is demonstrated. Vibration through
  `XamInputSetState` still needs a dedicated test.
- The next functional investigation is progression beyond the splash toward the
  frontend while using a complete asset tree.

## Update rule

Only promote an area to `IMPLEMENTED` after a Cars-specific runtime hit shows
correct behavior. Use `STUBBED` whenever an API intentionally returns a
simplified result, and document that behavior rather than treating registration
as implementation proof.
