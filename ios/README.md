# Lumen — AI Camera for iPhone

Point at something. Lumen figures out the scene, picks the lens, tunes exposure, coaches the framing and (if you allow it) takes the shot when everything lines up. All analysis is on-device.

**Requirements:** Xcode 16+, iOS 17+, a real iPhone (the simulator has no camera).

## Run it
1. Open `Lumen.xcodeproj`.
2. Target **Lumen** → Signing & Capabilities → pick your Team (bundle id `com.example.lumen`, change it if needed).
3. Plug in an iPhone and hit Run.

On Xcode 15: `brew install xcodegen && xcodegen` regenerates the project from `project.yml`.

## Architecture

```
AVCaptureSession (CameraService, session queue)
 ├─ PreviewLayer ───────────────► SwiftUI (CameraScreen)
 ├─ PhotoOutput ◄─ capture requests (quality prioritization, RAW, max dims, flash)
 └─ VideoDataOutput (portrait 420f buffers, frame queue)
       ├─► VideoRecorder (AVAssetWriter, HEVC + AAC)          — while recording
       └─► SceneAnalyzer (analysis queue, drops frames when busy, ~12 fps, thermal-aware)
              Vision: face landmarks, humans, animals, attention saliency,
                      scene classification, horizon, contours (leading lines)
              Pixels: luma histogram, sky chroma, horizon row, Laplacian sharpness,
                      motion, symmetry, background clutter, EXIF brightness value
              ▼ SceneAnalysis (main thread)
       CameraController (@MainActor orchestrator)
              ├─ CompositionCoach  → frame-specific guidance + score (debounced)
              ├─ AutoCameraEngine  → lens/zoom, EV bias, WB, shutter priority, fps, HDR flag
              │                      (hysteresis + cooldowns; manual overrides always win)
              ├─ AIDirector        → scene→subject→style→lens→exposure→framing→moment
              ├─ CreativeAdvisor   → golden hour (solar position or light color) + ideas
              └─ MotionMonitor     → level, pitch, shake (CoreMotion)
Post-capture: PhotoScorer (focus/exposure/composition/lighting/moment)
              EnhancementEngine (Core Image on Metal, skin-protected grading)
              CaptureLibrary (originals never modified, Photos add-only)
```

| Folder | What |
|---|---|
| `Camera/` | `CameraService` (all AVFoundation), `CameraController` (orchestrator), `VideoRecorder`, models |
| `Intelligence/` | `SceneAnalyzer`, `CompositionCoach`, `AutoCameraEngine`, `AIDirector`, `CreativeAdvisor`, `MotionMonitor` |
| `Processing/` | `EnhancementEngine`, `PhotoScorer` |
| `Library/` | `CaptureLibrary` (local store + Photos export) |
| `UI/` | Camera screen, overlays, controls, Pro panel, gallery, before/after, enhance, settings |

## What's real vs. what iOS controls

| Feature | How |
|---|---|
| Optical lens switching | Virtual multi-cam device (triple / dual-wide / dual). Lens stops come from `virtualDeviceSwitchOverVideoZoomFactors`; the AI only snaps to real lens stops. |
| 2× on 48MP iPhones | `secondaryNativeResolutionZoomFactors` — labelled as a **sensor crop**, not optical. |
| Macro | iOS switches to the ultra wide automatically on supported iPhones; the app detects it via `activePrimaryConstituent` and shows a MACRO badge. Not available elsewhere — the app tells you min focus distance. |
| Exposure | Continuous AE + AI exposure bias (sunsets −0.7 EV, backlit +0.3, food +0.3…), gradual 0.15 EV steps. |
| Shutter / ISO | Action mode runs a real shutter-priority loop (custom exposure, ≤1/500 s, ISO from metering offset). Pro mode: full manual. |
| White balance | Auto; daylight-locked (5600 K) for sunsets so AWB doesn't neutralize them. Manual Kelvin in Pro. |
| HDR / Deep Fusion | Applied by iOS when `.quality` prioritization is used. Apps can't toggle Smart HDR per shot — the HDR badge means "high-DR scene, quality pipeline engaged". |
| Night | Apple's Night mode isn't exposed to third-party apps. Night uses quality multi-frame capture + exposure tuning + steadiness coaching. |
| Stabilization | Photo: system multi-frame. Video: cinematic-extended / cinematic / standard, best the format supports. |
| Video fps | 24 (cinematic), 30 (low light), 60 (motion) picked automatically before recording; manual in Pro. |
| Portrait blur | Post-capture with Vision person segmentation (depth delivery is left off — it restricts lens switching). |
| Best Shot | 4–5 frame burst for people/pets/action, each scored (sharpness, eyes open, gaze, Vision face quality); best kept, others available to promote. |
| Auto-capture | Only when you enable it in Settings → AI Director, always with a visible countdown. |

## Privacy
No network code. Frames never leave the device. Location is optional (golden-hour timing only). Photos access is add-only.

## Status / limits
- Written without access to Xcode or a device — **expect a few compile fixes on first build** (API names were checked carefully but not compiled). Please send me the errors.
- No unit tests yet; next candidates: `CompositionCoach`, `AutoCameraEngine.zoomDecision`, `SolarPosition`.
- App icon is a placeholder (empty asset slot).
- Landscape-held recording rotates via track transform; verify orientation on device.
