# Mac Wallpaper Engine

> **AI disclosure:** This macOS port is a completely AI-generated project. AI generated all work specific to the port, including the code, interface, artwork, tests, build scripts and documentation, under human direction. The existing [linux-wallpaperengine](https://github.com/Almamu/linux-wallpaperengine) code and the GNU GPL license text come from their original authors.

A partial Apple Silicon port of [Almamu/linux-wallpaperengine](https://github.com/Almamu/linux-wallpaperengine). Runs local wallpapers in click-through windows behind desktop icons. The same project plays on every connected display, cropped to fill. Quitting reveals your usual macOS wallpaper.

**License: [GNU GPL version 3 only](LICENSE) (`GPL-3.0-only`).** This independent adaptation was modified on **2026-12-29**. Original linux-wallpaperengine code © Almamu and contributors. See [NOTICE](NOTICE) for credits and changes. This software comes **without warranty**, to the extent permitted by law.

## Run

Open **MacWallpaperEngine.app**. On first launch the wallpaper library appears. Reopen it from the mountain-and-wave icon in the menu bar → **Browse Wallpapers…**. Double-click a thumbnail to play it, or select one and click **Set Wallpaper**. Try **Aurora** for a built-in demo.

The library scans Steam’s default `431960` folder. Use **Add Folder…** for another Workshop library, an individual project containing `project.json`, or a directory of MP4, MOV or M4V files. The scanner checks the selected directory and its immediate project subfolders. Click the refresh arrow after new downloads. **Folders → Remove from Library** forgets a manually added location without deleting files.

Search by title, tag or folder ID, filter by wallpaper type, or click a heart to save a favorite. Thumbnails use project previews or a video frame when available. Browsing does not run web projects.

Choose **Hide Menu Bar Icon** to hide the icon while your wallpaper keeps playing. The app remembers this setting across launches. To restore it, reopen **MacWallpaperEngine.app** in Finder or Spotlight, then click the gear in the library and choose **Show Menu Bar Icon**. The gear also gives access to all other menu commands while the icon is hidden.

Use **Open Wallpaper…** to switch, **Stop Wallpaper** to clear the selection, or **Quit** to exit and remember the selection for next launch. When your Mac or display wakes, playback restarts automatically on each connected display. Keep the original files in place.

Choose **Launch at Login** in the menu bar to start the app and restore your wallpaper when you sign in. Approve it in System Settings if prompted. A checkmark means it’s enabled. Choose it again to turn it off. With no wallpaper selected, the app starts quietly in the menu bar.

### Performance and pause

Open **Performance…** in the menu bar or library gear menu. Changes apply to all wallpapers and save automatically on this Mac. They leave the wallpaper’s colours, layout and effect settings alone.

| Profile | Plugged in | On battery |
| --- | --- | --- |
| Balanced (default) | 30 FPS | 30 FPS |
| Battery Saver | 24 FPS | 15 FPS |
| High Quality | Display refresh rate | 60 FPS |
| Custom | 15, 24, 30, 60 or display rate | Same choices, set independently |

These are targets for Metal scene updates, SceneScript and pointer sampling, capped at each display’s maximum refresh rate. Movies, web pages and Core Animation (including sprites and particle emitters) have their own timing. All three presets limit updates to 15 FPS in macOS Low Power Mode. You can disable that limit or enable **Pause on battery**.

Use **Pause Wallpaper** and **Resume Wallpaper** for a manual pause. Sleep, screen lock and switching away from your login session also pause playback. Playback resumes when all pause conditions clear. A manual pause survives wake and clears when you stop, choose a wallpaper or quit.

By default, a full-screen window pauses only the display it covers. The app checks window bounds, level, opacity and process ID after window or Space changes. It captures no screen images for this check. Detection is approximate: some games or transparent windows may behave differently. Turn off full-screen pausing in **Performance…** if needed.

Pausing ends temporary web clicks. Web wallpapers unload and show a still image when available, then reload on resume. Unsaved page state can be lost. Opted-in system audio capture stops while all displays are paused and resumes with playback for the same wallpaper.

## Download from Steam Workshop

You need a Steam account that owns Wallpaper Engine. You can download individual items without CrossOver or a Windows Wallpaper Engine installation.

1. In **Browse Wallpapers → Workshop…**, open the Workshop link and copy an individual wallpaper’s URL or numeric item ID. Paste it into the panel.
2. Click **Download in Terminal**. If [SteamCMD](https://developer.valvesoftware.com/wiki/SteamCMD) is missing, the panel offers to install it with [Homebrew](https://brew.sh/) first. macOS may require Rosetta for the SteamCMD tool.
3. In Terminal, type your Steam account name. Enter your password and approve Steam Guard only when prompted by SteamCMD. The player never reads your login details. SteamCMD may cache its own session.
4. Wait for SteamCMD to report a successful download, then return to the library. It scans Steam’s default folder and `~/Library/Application Support/MacWallpaperEngine/SteamCMD/steamapps/workshop/content/431960`. If SteamCMD reports another location, use **Add Folder…** to select its `431960` directory.

### Sync subscriptions

Open **Workshop… → Sync Subscriptions… → Sync from Steam**. Sign in on Steam Community in the app. The player reads your Wallpaper Engine subscription pages and saves the latest list of titles and Workshop IDs locally. WebKit may remember your Steam sign-in. Web wallpapers use separate temporary browser storage.

Review **In library** and **Missing**, then choose **Download Missing** to fetch absent items via SteamCMD. SteamCMD signs in separately in Terminal and runs up to 20 items per batch. The library’s **Subscribed** filter shows local matches. Repeat the sync after changing subscriptions or switching accounts. It runs on request, never changes Steam subscriptions, and keeps local files if you unsubscribe. It does not check for updates to existing downloads. This feature relies on Steam Community’s page layout.

The downloader doesn’t expand collections or include the commercial shared assets needed by some scenes. Only play trusted projects: web wallpapers execute JavaScript, can access files in their project directory and may contact remote servers.

## Compatibility

Click the status under a wallpaper for details, or use **Any status** to filter the library. **Compatible** means the checks found no known blockers. **Partial** means some layers or effects may be missing. **Unsupported** means the app found a playback blocker. **Unknown** includes pending checks, unreadable metadata and third-party web projects, whose scripts the library never runs. Scene checks inspect metadata and texture references without decoding every texture. They cannot guarantee the final appearance.

**Wallpaper Settings…** appears in the menu bar and library gear menu while a scene or web project with supported controls is playing. Change switches, sliders, menus, colours or text and choose **Apply**. The app reloads the wallpaper and saves changes locally by project path after a successful load. **Reset to Defaults** reloads the original settings. Reloading turns off optional web input and system audio. Project files stay unchanged. Web wallpapers receive these values, so avoid entering sensitive information. File and directory pickers, conditional control layouts and some effect settings are unsupported.

### Customise a wallpaper

Select a trusted wallpaper in the library and click **Play & Customise…**. This starts playback, including scripts in web projects. For a running wallpaper choose **Customise…** in the library or **Customise Wallpaper…** in the app menu. Watch the desktop while you move a slider or type a value. Changes save automatically for that wallpaper on this Mac.

- **Colour** adjusts hue, saturation, brightness, contrast, gamma, warmth, grayscale and tint across the whole wallpaper. **Copy Colours To…** replaces only the colour settings of the library items you select, without starting them.
- **Position** adjusts zoom, offsets and flips. Scenes and movies also offer Fill, Fit, Stretch and Centre. Default follows **Fit Entire Scene** for scenes and fills the display for movies. Web pages use the display as their viewport; a page’s own styles can interfere with transforms.
- **Effects** appears for scenes. Expand a supported effect to adjust it, or turn it off. Depending on the scene, you can change bloom, water movement, cursor trails, particles, parallax and audio sensitivity. Multipliers start at 1×. Effects hidden by creator settings or skipped by the renderer have no controls. Some changes, such as particle size or scene layout, restart scene animation. Audio capture stays opt-in.

The reset arrow restores one value. **Revert** restores the adjustments from when the window opened. **Reset All** removes the app’s adjustments for this wallpaper. Use **Creator Settings…** separately for controls supplied by the author.

**Presets** saves named adjustments locally. **Export Current…** writes a JSON file; **Import & Apply…** applies one immediately. Use **Save As…** to keep the imported preset in the menu. Presets exclude project files, creator settings and permissions. Individual effects match by layer, effect position and type, so they may differ between scenes.

### Playback support

For a trusted web wallpaper, open the menu bar or library gear menu:

- **Share Pointer Movement with Web Wallpaper** forwards pointer positions on each display, even over other apps. This is off by default and resets when you stop or switch wallpapers. Pages can send data over the network. Synthetic mouse and pointer events may not trigger every interaction.
- **Enable Web Clicks for 30 Seconds** places the web wallpaper above desktop icons, below regular windows. Choose **Disable Web Clicks** to restore icons early. Try Aurora: movement shifts the stars and clicking regenerates them.

| Type | Support |
| --- | --- |
| Video | Muted looping with AVFoundation. H.264 MP4 is the safest choice. Formats requiring a separate codec may fail. |
| Web | Local HTML, CSS and JavaScript in WebKit. Supplies saved or default `applyUserProperties` values on load. Optional mouse movement and clicks. No audio spectrum or media integration. |
| Scene | Experimental. Reads loose files, `scene.pkg` and `gifscene.pkg`. Draws the first material texture per image layer, with position, scale, rotation, opacity, sprite animation, approximate mouse parallax and selected Metal effects. Supports raw RGBA, R8/RG88 masks, ImageIO images, BC1/2/3/7 and raw LZ4 compression. |

**Scene framing:** Scenes fill each display by default, cropping the edges when the aspect ratios differ. Choose **Fit Entire Scene** in the menu bar or library gear menu to show the whole composition without stretching. This preference applies to scenes using the Default layout. Empty space appears as black bars.

**Animated scenes:** On static image layers, Metal approximates recognized water ripples, waves, flow, foliage sway, swing, breathing, flame flicker, shake, distortion, spin, scrolling and texture transforms. A water ripple pass can use its packaged normal map. Move the pointer over water to create ripples. A separate cursor ripple effect can simulate wakes that spread, reflect off masked boundaries and decay on each display. Masked iris effects use the scene’s timing and movement settings. These effects leave desktop clicks alone. They depend on the effect files declared in the scene; the app cannot infer which parts of an ordinary picture should move.

**SceneScript (experimental):** Image layers can use simple `init`, `update`, `applyUserProperties`, `cursorEnter`, `cursorLeave` and `cursorMove` handlers for opacity, visibility, position, scale and rotation. The native interpreter accepts a limited set of arithmetic, comparisons, simple branches, vector expressions, time, cursor coordinates and numeric user properties. Hover uses the layer bounds on each display and leaves desktop clicks alone. Unsupported scripts keep the authored property value. General JavaScript, imports, shared state, media callbacks and script-driven audio processing are unavailable. Library checks parse metadata without running handlers.

**Clock layers:** The player recognizes a common SceneScript clock format with 12/24-hour and seconds options. It displays the Mac’s local time using the project font when available, without installing it. Clocks near cropped edges move inward to stay clear of the menu bar, notch and Dock on each display. Text layers requiring custom effects and other text scripts are skipped.

**Particles and lighting:** Scenes can emit particles from boxes and circles or follow the pointer on each display. Ordinary additive sprites use screen blending. Small missing sprites generally fall back to soft dots. Large missing sprites are skipped when no suitable fallback applies. The renderer estimates downpours from emitter spread, rate, lifetime and velocity. Scrolling streaks follow the scene’s rotation and particle motion, which may differ from rain painted into the background. Other refractive particles are skipped to avoid displaying their masks as solid shapes. Metal draws pointer ropes as curved ribbons using the scene’s particle sizes, colours, brightness and fade times. Missing trail textures use a soft profile. Lighting includes approximate radial lights, light shafts, pulse effects and bloom on individual image layers.

**React to System Audio…** appears in the menu bar and library gear menu when a loaded scene has an eligible audio-driven effect. Pulse effects use a selection of 16 approximate frequency bands from other apps. Other supported effects use overall volume. macOS may request Screen & System Audio Recording permission. The app uses ScreenCaptureKit with an audio output only. It processes samples locally, saves no audio, reads no screen frames or microphone input, and sends no audio data to web wallpapers. Select the command again to disable it. Switching or stopping the wallpaper also turns it off. Separate stereo channels, custom spectrum visualizers and playback of scene music are unsupported.

**2D puppet animation:** The app can play one visible animation layer on a single skinned mesh with up to 128 bones. It supports a subset of MDLV 13–23 files with 52- or 80-byte vertices. Newer animation sections require the selected clip to be first. Unsupported rigs fall back to the image. Physics, inverse kinematics, clipping groups, multiple blended clips and additional effects on skinned layers are unavailable.

The library marks approximations **Partial**. The renderer combines up to eight recognized effects per layer, uses one mask or flow map per effect, and skips effects with unreadable masks. It defaults to 30 frames per second and limits each output surface to 2,560 pixels on its longest side. Effects on animated sprites, custom shaders, 3D geometry, embedded video textures, general text rendering and commercial shared assets remain unsupported. Scenes can still look static or incomplete. The menu counts skipped objects, not individual effects. Projects with no drawable layers return an error.

## Build and test

### Automatic releases

[GitHub Actions](https://github.com/webboyt/MacWallpaperEngine/actions/workflows/release.yml) builds each new first-parent commit pushed to `main` on a self-hosted Mac. A merge commit represents the merged branch. [GitHub Releases](https://github.com/webboyt/MacWallpaperEngine/releases) use `main-<12-character commit ID>` tags and contain the ARM64 ZIP, matching GPL source archive and `SHA256SUMS`. Only the current `main` tip is marked latest. Existing releases are left unchanged. To retry a build, choose **Run workflow** on `main`. Leave **revision** blank for the tip or enter a full 40-character first-parent commit SHA.

**Historical workflow changes:** [GitHub restricts release creation](https://docs.github.com/en/rest/releases/releases#create-a-release) when an older commit adds or changes workflow files relative to today's `main`. The default token cannot create that tag. In this case the workflow warns, keeps the build as an Actions artifact for seven days and defers that release. To recover without granting more privileges, manually create the exact tag shown in the job summary at the indicated SHA, then use **Run workflow** on `main` with that SHA. The publisher verifies the tag before using it. For fully automatic historical releases, administrators can optionally configure `HISTORICAL_RELEASE_TOKEN` as a repository Actions secret with fine-grained **Contents: write** and **Workflows: write** permissions limited to this repository. Regular releases need no extra secret.

The build requires an online runner with the `self-hosted`, `macOS`, and `ARM64` labels and a current Xcode toolchain. After each build, the workflow uploads the release files and removes `build/` and `.build/` from the runner’s checkout, even if the build fails. If a build stays queued, check **Settings → Actions → Runners** for availability and labels. GitHub-hosted Linux runners select commits and publish releases. Only the publishing job has repository write permission. Keep the Mac isolated from personal data and restrict it to trusted workflows; this release workflow does not run on pull requests.

### Local builds

Use an Apple Silicon Mac, macOS 13 or newer, and a current Xcode or Command Line Tools installation. From this repository:

```sh
./scripts/release.sh
open build/MacWallpaperEngine.app
```

`scripts/release.sh` performs a clean build and creates `build/MacWallpaperEngine-arm64.zip` and `build/MacWallpaperEngine-source.tar.gz` alongside the app. For an incremental app-only build, run `./scripts/build.sh`. Both scripts initialize the upstream submodule if needed and check the bundled icon, architecture and signature. The icon is generated from `Artwork/Logo.svg`. Plain `make` still builds a development copy at the repository root.

The build signs locally with an ad hoc signature. No Homebrew packages or nested upstream submodules are needed. `make test` requires a logged-in graphical session with Metal. It generates temporary package and video fixtures, compares offscreen Metal frames and masks, checks malformed input, decodes LZ4 and BC1, and exercises Core Animation, WebKit and video looping in hidden windows. It doesn't test visible desktop placement or Spaces. To check a local scene that should animate, pass its folder to `.build/tests` after `make test`. This optional check expects a `scene.json` entry. It checks additive sprite transparency and compares animated Metal frames. Scenes without animated Metal layers must have a particle group.

To launch with a path, or with an already installed Workshop ID in `~/Library/Application Support/Steam/steamapps/workshop/content/431960`, run one of these while the app is closed:

```sh
open build/MacWallpaperEngine.app --args "/absolute/path/to/wallpaper"
open build/MacWallpaperEngine.app --args 1234567890
```

## Source and license

You may use, modify and redistribute this project under the [GNU General Public License, version 3](LICENSE). The `upstream` submodule pins [linux-wallpaperengine at a0ddce5](https://github.com/Almamu/linux-wallpaperengine/tree/a0ddce586e9ff12e9d31ca6b103f6036cc1b68fe). Its [packaging](https://github.com/Almamu/linux-wallpaperengine/blob/a0ddce586e9ff12e9d31ca6b103f6036cc1b68fe/packaging/archlinux/PKGBUILD#L9) specifies `GPL-3.0-only`.

**Browse the repository:** Choose **License & Source… → Show Source on GitHub** to open [MacWallpaperEngine](https://github.com/webboyt/MacWallpaperEngine) in your default browser.

**Get the matching source:** In Finder, right-click `MacWallpaperEngine.app`, choose **Show Package Contents**, then open `Contents/Resources/`. This folder contains `LICENSE.txt`, `NOTICE.txt` and `MacWallpaperEngine-source.tar.gz`. Extract the archive into an empty directory and run `./scripts/build.sh` there. It includes the upstream source files needed for this build, so no Git checkout or submodule download is required.

**Publishing releases:** Upload the matching `MacWallpaperEngine-source.tar.gz` beside `MacWallpaperEngine-arm64.zip` at no extra charge and keep it available while offering the binary. GitHub’s automatic source ZIP can omit submodule contents. Preserve copyright, license and warranty notices, and record further changes and their dates in `NOTICE`. Rebuild the source archive for each modified release. See [GPLv3 sections 4–6](LICENSE) for the full redistribution terms.
