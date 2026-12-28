# Edge-Tracked & Depth-Aware Streaming FX — Standalone Product Blueprint

> **Origin:** Born directly from the real-time Metal + CoreML matting/depth engine built in `open-360-link` (50–60 fps hair-accurate silhouette matting, optical depth bokeh, temporal motion trails, and zero-copy Syphon transparent output on Apple Silicon).

---

## 1. The Product Opportunity & Differentiation

Traditional Twitch, Kick, YouTube Live, and TikTok Live overlay packs (Own3D, Nerd or Die, StreamElements, Etsy) are **static or looping 2D WebM frames placed on top of a webcam**. They do not know where the creator's body, hands, headphones, or head are.

This product introduces **Camera-Reactive, Silhouette-Tracked & Depth-Occluded Live FX** running at 60 fps locally on the streamer's GPU:

| Capability | Why Streamers & DJs Pay For It |
|---|---|
| **Neon Fringe Motion Trails** | Real-time iridescent cyberpunk/custom-palette outlines + liquid motion trails hugging moving hands, hoodie, hair, and headphones (After Effects / Saber look, live at 60 fps). |
| **Silhouette Echo / Boiler Room Noir** | High-contrast monochrome or palette-tinted silhouette with multi-frame motion echo — instant DJ / music-producer / hype-stream visual identity. |
| **RGB Chromatic Motion Split** | 3-frame delayed R/G/B silhouette separation on fast movement (Spider-Verse / glitch-hop look). |
| **Behind-Subject Depth Overlays (AR)** | Live sub alerts, chat cards, stream titles, or 3D logos composited *behind* the streamer's head/shoulders using the real-time alpha matte + depth map. |
| **Zero-Green-Screen OBS Cutout (Syphon / Spout)** | Transparent BGRA GPU texture directly into OBS (Syphon on macOS, Spout on Windows) so creators float cleanly over gameplay with glowing edge trails and zero chroma-key spill. |
| **Event-Reactive Alert Bursts** | Stream in clean DSLR bokeh normally; automatically fire a 5-second *Neon Trail Burst*, *Gold Aura*, or *RGB Glitch* when Twitch/Kick receives a Sub, Gift, Raid, or Donation. |

---

## 2. Architecture & Repo Split (Webcam-Agnostic Standalone App)

Decouple the video FX engine from Insta360 UVC hardware so it works with **any camera**: webcams (Logitech, Elgato, Insta360, Sony ZV-E10 / Cam Link 4K), iPhone Continuity Camera, capture cards, or NDI/Syphon inputs.

```
┌──────────────────────────────────────────────────────────────────────────┐
│  Standalone Creator FX App (e.g. "AuraCam Studio" / "FringeFX Studio")   │
├──────────────────────┬──────────────────────────┬────────────────────────┤
│  Video Input Layer   │   GPU/ANE FX Engine      │   Zero-Copy Outputs    │
│  • Any UVC / DSLR    │   • Commercial Matting   │   • OBS Syphon (Alpha) │
│  • Continuity Cam    │     (MIT / Apache-2.0)   │   • OBS Spout (Win)    │
│  • Syphon / NDI In   │   • Fast Guided Filter   │   • Virtual Camera     │
│  • Virtual Scene     │   • DepthAnythingV2      │     (1080p60 / 4K60)   │
│                      │   • Trail Ring + Shaders │   • Native OBS Filter  │
├──────────────────────┴──────────────────────────┴────────────────────────┤
│  Local Event Bridge (ws://127.0.0.1:19420)                               │
│  • Twitch EventSub  • Kick Pusher  • StreamElements  • Streamer.bot      │
│  • Elgato Stream Deck Plugin  • Audio/Beat FFT Reactive Modulator        │
└──────────────────────────────────────────────────────────────────────────┘
```

### Phase Rollout
- **Phase 1 (macOS Apple Silicon MVP — 2–3 weeks from current codebase):**
  - Fork `Open360LinkVideoEngine` into a standalone Swift/Metal app with any-camera capture, Syphon transparent output (already built!), Virtual Camera 1080p60/4K60 (already built!), Creative FX shaders, and `.fxpack` import.
  - Add local WebSocket alert receiver (`ws://127.0.0.1:19420`) + Stream Deck HTTP trigger (`POST /trigger/neon-burst?duration=5`).
  - Add **Behind-Subject Text / Web Overlay Layer**: render a transparent `WKWebView` (StreamElements / Twitch alert URL) sandwiched **between** background and foreground matte (`comp = over(fg, over(webAlert, bg))`).
- **Phase 2 (Native OBS Studio Plugin — macOS Metal + Windows ONNX/CUDA/DirectML — 6–8 weeks):**
  - ~80%+ of Twitch/Kick gaming streamers are on Windows (RTX / DirectML).
  - Package the exact same shader graph + ONNX matting model as a native OBS Filter (`obs-fringe-fx`) so Windows & Mac streamers load `.fxpack` bundles straight inside OBS without an external app.

---

## 3. Commercial Licensing & MIT/Apache-2.0 Model Swap

Before selling closed-source commercial binaries or subscriptions, **replace GPL-3.0 `RobustVideoMatting (RVM)`**:

| Component | Current License | Commercial-Ready? | Action for Commercial Product |
|---|---|---|---|
| **Swift / Metal Pipeline, Shaders, Guided Filter, Bokeh, LUTs, CMIO VCam** | 100% Original Code | **Yes** | Own & license commercially. |
| **Syphon.framework** | BSD-2-Clause | **Yes** | Include BSD copyright notice in About/Licenses. |
| **Apple Vision (`VNGenerateForegroundInstanceMaskRequest`)** | macOS SDK | **Yes** | Free to ship in commercial macOS apps (macOS 14+). |
| **DepthAnythingV2-Small** | **Apache-2.0** | **Yes** | Keep as-is with Apache-2.0 attribution. |
| **RVM (`RobustVideoMatting`)** | **GPL-3.0** | **No** *(for closed-source)* | **Swap** before commercial launch (options below). |

### Commercial Matting Replacements (MIT / Apache-2.0)
1. **macOS Apple Silicon Fast Path (Zero Third-Party Weights):**
   - **Apple Vision Foreground Instance + Person Segmentation (`accurate`) + Fast Guided Filter** — already runs at 100+ FPS on ANE, 100% commercially cleared, zero model download size!
2. **Cross-Platform High-Precision Hair Matting (MIT / Apache-2.0):**
   - **BiRefNet-Lite / BiRefNet-Dynamic (`MIT`)** distilled/quantized to FP16 CoreML (Mac) & TensorRT/ONNX (Windows).
   - **MediaPipe Selfie Multiclass (`Apache-2.0`)** (separates *hair*, *skin*, *clothes*, *accessories* into distinct masks — unlocks **hair-only neon glow** or **clothes-only color swap**!).
   - **Custom Student Model (Own Weights):** Distill a lightweight MobileNetV4-UNet recurrent student on licensed/synthetic datasets (`Apache-2.0` training code) — 100% proprietary weights, ~3 ms FP16 on M3/RTX.

---

## 4. Sellable `.fxpack` Bundle Format

Make overlays modular, hot-loadable ZIP bundles (`.fxpack`) so you (and eventually third-party designers) can ship new themed drops every month without updating the app binary:

```text
Cyberpunk_Overdrive.fxpack/
├── manifest.json          # Pack metadata, version, author, license key check
├── presets/
│   ├── neon_trail_default.json
│   ├── sub_hype_burst.json
│   └── noir_intermission.json
├── luts/
│   ├── CyberNight_Rec709.cube
│   └── NeonSkinSafe.cube
├── backdrops/
│   ├── Rainy_NeoTokyo_Loop.mp4
│   └── Neon_Grid_4K.png
├── shaders/               # Optional parameterized Metal / WGSL / HLSL effect graphs
│   └── aura_ribbon.json
└── triggers/
    └── twitch_kick_events.json   # Maps sub/raid/gift -> preset + burst duration
```

---

## 5. Monetization & Go-To-Market

### Revenue Tiers (Hybrid App + Marketplace + Agency)
1. **Creator App Subscription or Lifetime License (LemonSqueezy / Stripe / Shopify):**
   - **Free Tier:** Clean bokeh + 1 basic outline + watermark or 720p Syphon trial (viral TikTok/Twitch Clips funnel).
   - **Pro Creator:** **$9/mo** or **$69 one-time** — 1080p60/4K60 Syphon + Virtual Camera + all core FX modes + Twitch/Kick alert triggers + Behind-Subject Browser Source.
2. **Themed `.fxpack` Overlay Drops ($15–$35 one-time per pack, or $19/mo All-Access Pass):**
   - *Cyberpunk Overdrive Pack* (Neon Fringe Trails + Rainy Neo-Tokyo animated backdrop + Cyber LUT)
   - *Boiler Room / DJ Visuals Pack* (Beat-reactive Silhouette Echo + Monochrome/Strobe shaders)
   - *Spider-Verse / Anime Glitch Pack* (RGB Motion Split + Halftone Background + Speedlines)
   - *Pro Broadcast / Sports Pack* (Behind-Head Ticker + Depth Bokeh + Crisp Broadcast LUTs)
3. **High-Ticket Custom Creator Packages ($350–$1,500 done-for-you):**
   - Fastest cashflow & best marketing: build custom branded depth-occluded studios + signature reactive sub-auras for 5–10 mid-sized Twitch/Kick/YouTube creators & DJs in exchange for showcase reels and affiliate links (25–30% recurring commission).

### Viral Distribution Loop
- Record 15-second vertical demos directly from Studio (like the CleanShot Neon Trail + Silhouette Echo clip) showing **"No green screen. No After Effects. Live on Twitch/Kick at 60 fps."**
- Post side-by-side splits on **TikTok, YouTube Shorts, Instagram Reels, X, and r/OBS / r/Twitch** with a link to a free Mac beta + Windows OBS waitlist.
- Partner with OBS/streaming tutorial YouTubers (Nutty, Harris Heller / Senpai Gaming, Gaming Careers, EposVox) who actively feature novel real-time OBS shader plugins.
