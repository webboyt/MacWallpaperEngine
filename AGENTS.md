# Mac Wallpaper Engine — agent guide

These instructions apply throughout this repository. Read them before making changes. Read [README.md](README.md) for user-facing behavior and [NOTICE](NOTICE) for provenance. Check the actual code and workflow before relying on a historical detail here.

## Mandatory Git workflow

1. **Start each new change request on a fresh, dedicated branch.** This includes documentation, CI, fixes and changes to this file. Read-only investigation can happen anywhere. Before editing, run `git status -sb`, `git branch --show-current` and `git log -1 --oneline`. Preserve any user changes, including staged files. If work overlaps, isolate it or resolve the conflict with the user before proceeding.
2. **Never edit, stage or commit on `main` or a detached HEAD.** For independent work, create a descriptive branch from the current trusted mainline, e.g. `git switch -c fix/workshop-pagination origin/main` after fetching if available. If offline, verify the local base. For work explicitly dependent on an unmerged change, branch from that change. Never switch to `main` just to start work. Verify the new branch name before writing and again before committing.
3. **Commit every completed change to its task branch.** Keep follow-ups within the same active request on that branch. Run appropriate checks, stage only intended paths, inspect `git diff --cached` and run `git diff --cached --check`. Make a descriptive commit for each completed change without waiting for a separate commit request. Verify with `git status -sb` and `git log -1 --oneline`. If a commit is blocked, report why and preserve the work.
4. **Leave the work on the task branch. Never ask whether to merge.** Only merge into `main` when the user explicitly requests that merge. Perform the merge locally, keeping edits, conflict resolution and development commits on the task branch. If integration is blocked, explain the blocker. Never bypass branch protection.
5. **Never push anything. The user handles all pushes manually.** Keep commits, branches, tags and explicitly requested merges local. Never run `git push` or use a GUI, API, automation or another agent to push on the user's behalf.
6. Report the local branch, commit ID, checks run and anything unverified. Distinguish successful local builds from published releases. Never collect credentials.

## Purpose and constraints

- [webboyt/MacWallpaperEngine](https://github.com/webboyt/MacWallpaperEngine) is an independent, partial Apple Silicon port of [Almamu/linux-wallpaperengine](https://github.com/Almamu/linux-wallpaperengine). The goal is to play local and owned Steam Workshop wallpapers on macOS without CrossOver or a Windows installation. It is a native menu bar app, not the commercial editor.
- Target: `arm64-apple-macos13.0`. Swift, AppKit, SwiftUI and a small C++20 bridge. The Makefile invokes `swiftc` and `clang++` directly. No Xcode project, SwiftPM manifest or Linux runtime stack is required. Preserve the macOS 13 deployment target unless the user requests a change.
- The macOS-specific work is entirely AI-generated under human direction. Keep the README disclosure, original upstream credits, dated modification notices, GPL text and warranty disclaimer. Record changes to the distributed work and their dates in `NOTICE`. Keep this guide current when behavior or workflow changes.

## Code map

| File | Responsibility |
| --- | --- |
| `Sources/main.swift`, `Info.plist` | Accessory app entry point and bundle metadata. Bundle ID `local.macwallpaperengine.player`; changing it affects preferences and login registration. |
| `Sources/Player.swift` | `App` manages the status menu, library window, login item, project loading and restoration. `Desktop` owns a click-through window per screen, above the desktop and below icons, across Spaces. Displays share a project. Close old players, web views and timers on switches and display changes. |
| `Sources/Library.swift` | SwiftUI gallery, thumbnail generation, filters, search, favorites, folder management and installed Workshop IDs. Scan only the selected folder and immediate project directories. Normalize paths, deduplicate projects and isolate malformed entries. Removing a library folder must leave files intact. |
| `Sources/Compatibility.swift` | Background playback estimates and library badges. Inspect scene metadata and local assets without running projects. Keep checks aligned with the renderer. |
| `Sources/Project.swift` | Resolve project folders, `project.json`, direct movies, HTML or scenes. `localFile` confines referenced assets to the project root. `Assets` indexes `scene.pkg` and `gifscene.pkg`, reads packed entries by offset and falls back to loose files. |
| `Sources/Archive.h`, `Sources/Archive.cpp` | C interface to the pinned upstream C++ package parser. Preserve length, count and offset checks and keep exceptions inside C++. |
| `Sources/Scene.swift` | Resolve scene → model → material → base texture. Read TEX containers, raw LZ4, ImageIO/RGBA and Metal BC1/2/3/7. Core Animation draws transformed image layers, sprites and approximate mouse parallax. |
| `Sources/Effects.swift` | Translate known scene effects into native Metal texture warps. Share detection with compatibility checks. Keep project shader code out of the Metal compiler. |
| `Sources/Particles.swift` | Bounded Core Animation emitters, per-display cursor trails and radial lights. |
| `Sources/Overlays.swift` | Fallback pointer ropes and limited local clocks. Use project fonts without installing them. Clear overlay state and stop clock timers on teardown. |
| `Sources/Ribbon.swift` | Per-display Metal pointer trails. Sample particle appearance at emission, bound the mesh and acquire drawables off the main thread. |
| `Sources/RippleField.swift` | Bounded Metal wave simulation for cursor ripple effects. Keep mutable grids per display and surface. |
| `Sources/Puppet.swift` | Bounded MDLV/MDLS/MDLA reader, bone transforms and Metal skinning for a single 2D mesh and clip. |
| `Sources/Audio.swift` | Optional ScreenCaptureKit audio levels and 16 mono frequency bands for native scene effects. Never register video output, save audio or pass samples to web content. |
| `Sources/SceneScript.swift` | Bounded native expression parser and per-display image-layer handlers. Never execute arbitrary project code or run handlers during library inspection. |
| `Sources/WallpaperSettings.swift` | Validate manifest controls, resolve user bindings and edit per-project preferences. Save only validated overrides under `wallpaperSettings.<resolved path>` after successful loads. |
| `Sources/Appearance.swift`, `Sources/AppearanceEditor.swift` | Live colour, position and native scene adjustments. Store validated settings under `appearance.<resolved path>` and named presets in `appearancePresets`. Keep creator settings, file paths and permissions out of presets. Copying colours must never start playback. |
| `Sources/Performance.swift` | Global `playbackSettings`, power source notifications, per-display frame limits, pause conditions and the Performance panel. Full-screen detection uses window metadata only. |
| `Sources/Workshop.swift` | Validate item links/IDs and launch interactive SteamCMD downloads. |
| `Sources/Subscriptions.swift` | Read Steam Community subscription pages, validate pagination, compare against installed IDs and offer missing downloads. |
| `Artwork/Logo.svg`, `Artwork/BuildIcon.swift`, `Aurora.html` | Editable mountain-and-wave logo, macOS icon generation and bundled offline web demo. `Artwork/Logo.png` is a separate export. |

Keep UI and window lifecycle on the main actor. Do expensive loading, indexing and thumbnail work off the UI thread. Preserve cancellation checks so stale loads cannot replace newer selections. Follow existing Swift formatting (two spaces, `xcrun swift-format`); limit formatting to changed files.

## Playback and state

- **Fix the renderer for all wallpapers.** Never edit downloaded wallpapers or add per-wallpaper overrides to playback or compatibility checks. Do not identify projects by Workshop ID, title, folder, asset names, hashes or distinctive parameter combinations. Follow shared format semantics, authored transforms and material settings. Use conservative, documented fallbacks for unsupported features. Reproduce regressions with synthetic fixtures and verify that renaming assets leaves behavior unchanged. Installed wallpapers are read-only integration inputs; apply the same checks regardless of identity.

- Video uses muted `AVQueuePlayer`/`AVPlayerLooper` with aspect fill by default. H.264 MP4 is the safest test. Format support follows AVFoundation.
- Per-wallpaper layout overrides take precedence over Fit Entire Scene. Keep pointer coordinates aligned under zoom, pan and flips. Apply colour changes without restarting playback and derive scene adjustments from the unmodified effect stack.
- Web uses a nonpersistent `WKWebView`, project-scoped local read access and saved or default `applyUserProperties` values. Web content can execute JavaScript and contact remote servers. Browsing thumbnails must never execute projects. Keep Steam login storage isolated from wallpapers.
- Web pointer sharing is opt-in per playback. Native web clicks temporarily raise the wallpaper above desktop icons for 30 seconds. Restore click-through on timeout, refresh and project changes.
- Manual, power, sleep, lock and per-display full-screen pauses can overlap. Resume only when all applicable conditions clear. Pause timers, scene time and video, cancel web clicks and unload web pages until resume. Suspend opted-in audio capture when all displays pause. Preserve manual pause over wake. Use synthetic power, screen and session events in tests.
- Frame limits apply to app-driven rendering and input. Preserve playback speed and the 30 FPS Balanced default. Share immutable uploads within a scene only. Keep grids and reusable vertex buffers per surface and wait for completion before reuse.
- Scene support is experimental. Only the base texture of the first material pass is drawn. Static image layers can apply up to eight approximate Metal effects with masks and pointer ripples. Particles, lighting, bloom, SceneScript and puppet animation are limited approximations. Preserve the static fallback, off-main drawable acquisition and surface cleanup. Missing features include the full upstream shader pipeline, text, 3D, embedded video textures and commercial shared assets. A skipped-object count does not capture every omitted effect. Preserve useful errors for scenes with no drawable layers.
- System audio capture requires per-playback opt-in and stops on project switch, Stop or quit. Test with synthetic levels; do not trigger macOS recording permissions during automated tests.
- `UserDefaults` keys: `lastWallpaper`, `favorites`, `libraryFolders`, `subscriptions`, `subscriptionSync`, `hideMenuBarIcon`, `fitEntireScene`. Scenes default to aspect fill. Keep pointer input relative to the fitted canvas when fitting is enabled. Quit preserves the last selection; Stop clears it. Keep the library gear menu and Finder reopen handler available so users can restore a hidden menu bar icon. `SMAppService.mainApp` controls opt-in Launch at Login. Do not change the user's login settings during tests.

## Steam integration

Wallpaper Engine app ID: `431960`. Default search roots:

```text
~/Library/Application Support/Steam/steamapps/workshop/content/431960
~/Library/Application Support/MacWallpaperEngine/SteamCMD/steamapps/workshop/content/431960
```

- Match numeric folder IDs or manifest `workshopid`. Preserve IDs as decimal strings across JavaScript and `UInt64` in Swift. The app also accepts a local path or installed numeric ID as its first argument.
- **Workshop → Sync Subscriptions → Sync from Steam** is manual and one-way. Steam Community sign-in uses WebKit. Extract only listing data on validated HTTPS Steam pages. Steam's HTML can change; test selectors using fixtures. Keep the last good snapshot on partial or failed reads. Never subscribe, unsubscribe, delete files or start playback as a side effect of sync.
- SteamCMD is optional and separate from WebKit login. Downloads require an account owning Wallpaper Engine. The app can offer a Homebrew install and opens a temporary `.command` in Terminal. Only parsed numeric IDs enter generated commands, in batches of up to 20. Keep passwords, Steam Guard codes, cookies and tokens out of app code, logs, fixtures and Git. Do not bypass ownership checks. Downloads do not expand collections or update existing items automatically.

## Build and verification

**Do not build the app locally unless the user explicitly requests a build.** The only exception is a temporary build needed for testing. This includes `make test`, which also builds the app. Prefer checks that do not require a build when they suffice.

For test-only builds, use an isolated temporary directory so existing builds stay untouched. After testing, even on failure, remove the temporary app and all build artifacts you created. Never delete or overwrite pre-existing user files or builds. Keep a local build only when the user requested it.

Run commands from the repository root on Apple Silicon with current Xcode or Command Line Tools. Choose checks appropriate to the change.

| Command | Purpose |
| --- | --- |
| `git submodule update --init -- upstream` | Initialize the pinned upstream checkout before plain `make` on a fresh clone. Nested submodules are unnecessary. |
| `make` | Build the development `MacWallpaperEngine.app` at the repository root. |
| `make test` | Compile and run `Tests/main.swift`. Requires a logged-in graphical session with Metal. |
| `./scripts/build.sh` | Incrementally build and verify `build/MacWallpaperEngine.app`. |
| `./scripts/release.sh` | Clean build, package and verify `build/MacWallpaperEngine-arm64.zip` and `build/MacWallpaperEngine-source.tar.gz`. |
| `open build/MacWallpaperEngine.app --args "/absolute/path/to/project"` | Manual playback check with the app closed. Use trusted content only. |

Build scripts initialize missing upstream sources. `make`, tests and release scripts share `.build/`; run them sequentially because a clean release removes intermediates. Keep `lipo "$binary" -verify_arch arm64` in that order for Xcode 16.4. Ignore generated apps, archives, intermediate objects and local Steam downloads.

Tests use temporary fixtures, hidden desktop windows, WebKit extraction, simulated SteamCMD batches and library matching. They cover malformed packages, LZ4, BC1, sprites, H.264 looping and basic UI layout. They do **not** establish live authenticated Steam behavior, full Workshop compatibility, visible placement across monitors/Spaces or launch at login. Report what was actually tested. For docs-only changes, verify links, paths, instructions and the staged diff.

## Licensing and releases

- `GPL-3.0-only`. `upstream/` is a Git submodule, pinned at `a0ddce586e9ff12e9d31ca6b103f6036cc1b68fe` at the time of writing. Check `git submodule status` for the current pin. Avoid incidental upstream edits or version bumps. The build compiles upstream `PackageParser.cpp` and `Log.cpp` with local bridge code.
- The Makefile’s `SOURCE_FILES` list must include everything needed to rebuild, including required upstream headers, scripts, assets and new dependencies. The app bundles matching source, `LICENSE.txt` and `NOTICE.txt` under `Contents/Resources`, accessible through **License & Source…**. For packaging changes, extract the source archive into an empty directory and verify `./scripts/build.sh` works without a Git checkout. GitHub’s automatic source ZIP can omit submodules.
- `.github/workflows/release.yml` builds each new first-parent commit pushed to `main`. Only an explicitly authorized integration should reach `main`. Feature branches do not trigger releases. Manual dispatch on `main` accepts its tip or a full first-parent SHA. GitHub-hosted Linux jobs select revisions and publish; only publishing has `contents: write`. Keep untrusted PR code off the self-hosted Mac (`self-hosted`, `macOS`, `ARM64`). Historical workflow changes may defer a release; see README for recovery. Never push tags or handle release tokens for the user.
- Releases use `main-<12-character SHA>` tags. Publish the ARM64 ZIP, matching GPL source archive and `SHA256SUMS` together. The build job always removes `build/` and `.build/` from the self-hosted Mac after the upload step, including on failure. The workflow verifies packaging and checksums; the graphical test suite runs separately. Builds are ad hoc signed and **not notarized**. Never claim Apple distribution signing or successful CI without verification.
