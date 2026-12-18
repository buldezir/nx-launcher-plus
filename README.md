# NX Launcher+

A small native macOS app (Apple silicon, macOS 26+) with two jobs:

1. **Launcher** for games built with [NX2Apple](https://github.com/LNPANDY/NX2Apple) for “This Mac”: a big-screen home
   for every game app in your library folders (default `~/NX2Apple`), nxnative builds and MacNativeGames builds alike,
   each tile labelled with its engine. The selected game's art fills the screen,
   with its title, details (genre, last played, playtime, cloud saves) and actions above a shelf of large tiles, most
   recently played first. Use it from the couch with a controller: D-pad or stick to move, A to play, X for the
   game's settings, Y to quit a running game, ↑ to the action buttons, B to go back, LB/RB to page, Menu (Start) for
   NX Launcher+'s settings, View (Back) for full screen. With a keyboard: arrows, Return, Esc, ⌘I game settings, ⌘,
   settings, ⌃⌘F full screen, ⌘⌫ quit game, or type a letter to jump. Hints at the bottom show the connected
   controller's buttons and can be clicked. The app's settings (library, in-game menu, controllers, cloud saves, game defaults,
   streaming) are a controller-driven page too; ⌥⌘, opens the regular Settings window.
   - **In-game menu**: hold Guide / Home for half a second while playing (Settings → In-Game Menu → *Open with*: tap
     or hold Guide, Back + Start, L + R + Back + Start, or off) to open a menu over the game, full-screen games
     included: **Resume**, **Screenshot** (the game's window as a PNG in Pictures → NX Launcher+; needs Screen
     Recording, asked for on the first one), **Swap A/B and X/Y**, **Library** (the game keeps running) and **Quit
     game** (press A twice). It also lists the controllers with their batteries. It floats over the game, which stays in
     front: controllers read through SDL or Flydigi's protocol go to the menu only, but the game may still see presses
     from one macOS reads itself. B or the trigger again go back to the game. Controllers are watched in the background (the game
     still gets every input). A tap of Guide may also reach the game (nxnative's Home prompt) or macOS (System
     Settings → Game Controllers), so holding it is the default. **⌥⎋** (or ⇧⌘⎋, ⌃⌥Q, off) quits the game in front
     at once: a system hot key held only while a game runs, so it needs no extra permission. Either way the library
     comes back once the game is gone (macOS otherwise leaves a full-screen game's Space for another app's). From a streaming client,
     whose player cannot see the menu, the trigger brings the launcher back (or quits a game streamed by itself).
   - **Guide with no game running** brings the library to the front, from any app (also when its window was closed).
   - **More than one display** (a TV next to the laptop): the top bar's **Move to …** button (Up from the shelf, with
     the controller) moves the library to the next display, in full screen if it was. Games started from the library
     open on its display: nxnative is told where (`DM_SCREEN`), a MacNativeGames window is moved there before it goes
     full screen (Accessibility). A game already running stays where it is.
     A MacNativeGames game's **Aspect ratio** (Settings… → Display: Tears of the Kingdom, Ocarina of Time, Donkey Kong
     Bananza) is *Auto* by default: of the four their panels offer (16:9, 16:10, 21:9, 32:9), the one closest to that
     display's shape (or the streaming client's picture), passed as `TOTK_ASPECT` at start. A fixed ratio, or the
     game's own choice, can be picked instead.
   - **Controllers macOS does not support.** Settings → Controllers → *Read controllers with*: **macOS** (the
     GameController framework only), **macOS + Flydigi** (the default: Flydigi controllers such as the Vader 5 Pro and
     Apex 6 too, read through Flydigi's own vendor HID protocol, with gyro and back paddles), or **SDL** (SDL3 reads
     every controller, Flydigi's and many other HID pads included). Such a controller drives the launcher, quits a game
     with the in-game menu, and reaches the game in front when it was started on the Mac: an nxnative game through
     NXRemote (loaded into its `dmhost` at launch), a MacNativeGames game through a DSU server of NX Launcher+'s (it
     sends only while such a controller is connected). With *Also in games opened elsewhere* (on by default) a
     MacNativeGames game opened from Finder or the Dock gets them too while NX Launcher+ runs: NX Launcher+ points the
     game's own DSU setting (`dsu.txt`, `dsu-server.txt`, `dsu-slot.txt`) at its server, and leaves one the player made
     in the game alone. They are players 1, 2, … in connection order, buttons, sticks
     and gyro, with the face-button setting below. With SDL, pads macOS reads too (Xbox, DualSense, …) only
     drive the launcher, since games read them themselves. A Flydigi controller sends its input only with "Allow
     third-party apps to take over mappings" on in Flydigi Space Station; Settings says so when it is off. While NX
     Launcher+ holds a Flydigi controller its XInput side is quiet; quitting the app lets it go. **Rumble**: an nxnative
     game's reaches them. NXRemote takes the rumble of the players these controllers drive through nxnative's haptics sink
     (`dm_haptics_apple_set_sink`, made for its own Switch 2 and HID pads), mixed into a strong and a weak motor as
     nxnative mixes it for two-motor controllers, with the game's Rumble strength, and silence when the game loses
     focus; NX Launcher+ plays it on the controller, Flydigi's motors through its vendor protocol (as SDL drives them) or
     SDL's rumble, while that game gets the controllers. A player another controller rumbles for is left to it. A
     MacNativeGames game's rumble does not reach them yet: DSU has none in MacNativeGames ("DSU rumble extensions are not
     implemented"), and its rumble profiles cannot write Flydigi's command bytes.
   - **Swap A/B and X/Y in games** (Settings → Controllers, off by default): Switch games expect Nintendo's layout, so
     by default an Xbox or PlayStation controller plays by position (the bottom button is Switch B, the right one
     Switch A). Turned on, every such controller presses the Switch button its label names, on every path into a game:
     a stream client's controllers, SDL / Flydigi pads, a MacNativeGames game's own controllers (`TOTK_FACE_BUTTONS=label`,
     while the game's controller type is Auto) and an nxnative game's (dmhost has no setting for it, so NXRemote is
     loaded with `NXL_SWAP_FACE=1` and trades GameController's A/B and X/Y in the game's process). Nintendo controllers
     keep their labels either way; the launcher's own menus keep "bottom confirms". It applies from a game's next
     start. It replaces the stream's "Xbox / PlayStation face buttons" choice (By label carries over as on).
   - **Controller batteries**: a controller that reports its battery (GameController's battery, Flydigi's info reply,
     SDL's power info, or a streaming client's battery event) shows it next to "Controller" in the launcher's bottom
     bar (orange at 20% or less), in Settings → Controllers, and for a streaming client's controllers in the stream
     panel and the menu bar menu. **Settings** (X) opens the game's own launch
   options from its `dm/launcher.json` as a full-screen list made for a controller: ↑↓ pick, ←→ change, A cycles,
   Y returns a setting to the default, B closes. They are stored where `nxnative` reads them (`org.nxnative.<titleid>`
   defaults).
   Right-click a tile for more: Saves, open saves folder, open log, show in Finder (and its other copies).
   - **Saves** (the selected game's Saves button, right-click → Saves…, or Saves in its Settings) lists every place a
     save of the game is, for both engines: nxnative's in each library folder (`<folder>/save/<TitleID>`) and in the
     cloud folder (`<TitleID>/save.dmsync`), the MacNativeGames build's on this Mac (its profile's save area, or the
     folder its app names with `DM_SAVE`) and in the cloud folder (`<game name>/Users/<user id>/Saves/current`), and
     backups. Each shows when it was saved, its size, which places hold the same save, and which one the game plays
     (the dot). A on a place lists where its save can go and what each copy would replace; A on one, then on Replace,
     copies it:
     - what the copy replaces is kept first in `~/Library/Application Support/NXLauncherPlus/Save Backups/<TitleID>/`
       (the newest 10 of each game); nothing is replaced unless it is kept. Backups and nxnative's own
       (`<TitleID>-backups`) are places to copy from too;
     - a save written to nxnative's cloud file is packed as nxnative packs it (same hash, so nxnative takes it as its
       own); one written to MacNativeGames' cloud folder is the next generation, so every device takes it at its next
       start;
     - when the game syncs (cloud saves on), a copy to the place it plays from goes to its synced place too, and is
       recorded as in step there (nxnative's `<TitleID>.sync`, MacNativeGames' `cloud-sync/<user>.plist`), so the game
       neither asks nor sends an older save back;
     - while the game runs, nothing is copied.
   - **More than one library folder** (Library → Add Folder…, or Settings → General → Library Folders): games on an
     external drive next to the Mac's own. A folder on a drive that is not connected shows "Not connected" and its
     games come back when the drive does. A game still being copied shows once the copy is done (Finder sets the
     executable bit last). A game in more than one folder shows once: its newest version, else the copy
     in the folder higher in the list (↑ moves a folder up). With more than one folder the selected game shows which
     folder it is played from. An nxnative game keeps its saves and log in the folder it is played from
     (`<folder>/save/<TitleID>`), so two copies of it have saves of their own; a MacNativeGames game keeps them in its
     profile (or its `DM_SAVE` folder), the same for every copy.
   - **Settings → Defaults** sets the basic launch options for every game (frame rate, render scale, console mode,
     language, display mode, rumble). A game's own choice wins: in its Settings sheet a game-specific value is marked ⟲
     (click to go back to the default). Shared values reach a game through the launch environment, so they apply when
     the game starts from NX Launcher+, and only for values that game's launcher.json offers. Advanced options (present
     snapshots, encode thread, frame hold, …) are tuned per game and set only in each game's Settings: shared, they
     overrode those choices (Tears of the Kingdom with present snapshots and the encode thread on ran at 20 fps).
   - **Present snapshots off** (Settings → Defaults, on by default): games whose tested default turns present snapshots
     on (profiles tested on an iPhone, e.g. Breath of the Wild) start with them off. On a Mac in fullscreen they made the
     engine's frame step read cheap frames as late and hold the game at 20 fps. A game's own Settings can turn them on.
   - **Cloud saves** use nxnative's own save sync: each game's save goes to `<folder>/<TitleID>/save.dmsync` in iCloud
     Drive after it saves, and the newest copy comes back when the game starts. That is the same file the NX2Apple iPhone
     app syncs, so pointing it at the iPhone app's folder shares saves between them. Turn it on for all games in
     Settings → Defaults, or per game in its Settings sheet (Default / On / Off). The folder is written to the game's
     `cloudSaves.folder` preference, the one NX2Apple's settings window uses, so starting the game from Finder syncs too.
     The first time it is turned on, macOS asks to let NX Launcher+ access iCloud Drive.
     With "Optimize Mac Storage", iCloud Drive leaves saves made on other devices in the cloud until opened; while cloud
     saves are on, NX Launcher+ keeps every `save.dmsync` in the folder downloaded (at start, when the folder changes,
     every minute, and right before a game starts). Backups stay in the cloud.
   - **MacNativeGames builds.** NX2Apple can also build a game with
     [MacNativeGames](https://github.com/ly05010419/macnativegames) (Tears of the Kingdom, Breath of the Wild, Donkey
     Kong Bananza, Pokopia). Such an app (`org.macnativegames.*`, one executable that is launcher and game) shows up in
     the library like the others, under its title ID (from the folder NX2Apple built it in), so its play history
     carries on from the nxnative build. NX Launcher+ opens it as an app, as `open --env TOTK_LANG=ru <app>` would.
     - **Language**: the build has no language choice of its own (it follows the Mac's). Its Settings sheet has *Game
       language* (Mac's language or a Switch language), passed as `TOTK_LANG`; without a choice of its own it follows
       Settings → Defaults → Game language, as nxnative games do.
     - **Display mode**: the build always opens in a window and has no setting for it. Its Settings sheet has *Display
       mode* (Window / Fullscreen); without a choice of its own it follows Settings → Defaults → Display mode, as
       nxnative games do. For full screen NX Launcher+ puts the game's window in full screen through Accessibility once
       it is in front (so it needs Accessibility allowed; a game started from a stream stays a plain window).
     - **Settings**: the build keeps its settings in one-word files under
       `~/Library/Application Support/MacNativeGames/<TOTK|BotW|…>/` that its own settings panel (key 1, or L3 + R3)
       writes. The Settings sheet edits the main ones there, those the build reads (found in its executable): resolution
       (Ocarina of Time's canvas, Donkey Kong Bananza's render size), Ocarina of Time's quality profile, frame lock or
       MetalFX interpolation, overlay, FPS graph, HDR (Tears of the Kingdom), controller type, rumble and its strength,
       gyro, mouse, background controller input; a change applies from the game's next start. A choice is always
       written: with no file the game takes its own default (Ocarina of Time locks at 30 fps). Resolution also offers
       *Auto (fits the display)*: at each start from NX Launcher+ the file gets the size for the display the game opens
       on (or a stream client's picture): its height up to 1440 lines (720p, 1080p, 1440p), and from 2000 lines 1440
       upscaled with MetalFX (Tears of the Kingdom 2K + MetalFX, Ocarina of Time 4K from 2K; Donkey Kong Bananza draws
       1440 lines at the aspect ratio it is given, 3360×1440 at 21:9). A start from Finder keeps the last one. Frame lock, rumble and
       Ocarina of Time's quality profile follow Settings → Defaults (Frame rate, Game rumble, Console mode) while the
       game has no choice of its own: NX Launcher+ writes the file for it, and a change made in the game's panel makes
       it the game's own.
     - **Cloud saves** go through the same folder with the build's own save sync: `TOTK_CLOUD_SAVE_FOLDER` at launch
       (and the Save Sync folder in `org.macnativegames.save-sync`, so a start from Finder syncs too), the save in
       `<folder>/<game name>/Users/<user id>/Saves/current`. Off is `TOTK_CLOUD_SAVE_DIR=0`.
     - **Saves from the nxnative build** move before the first start, with the cloud folder as the source of truth: a
       new profile takes the user whose save is newest in the cloud folder (so every Mac and iPhone plays as the same
       user); a user with no save there gets the old `<folder>/<TitleID>/save.dmsync` unpacked there as generation 1 (and
       in its own empty save area); without sync, an empty save area gets the cloud's save, else the old Mac one in
       `<library>/save/<TitleID>` (the newest of the library folders). A save already there, on either side, is never
       replaced: the game's sync decides.
     - **Builds with their own save folder.** NX2Apple's shared-save builds (Info.plist `MNGSharedSave`) set `DM_SAVE`
       in the app (`~/NX2Apple/save/<TitleID>`): the game keeps its save there, plays as one fixed user and does not
       sync. Before the first start an empty one gets the newest save of the game's other places (nxnative's in any
       library folder or the cloud folder, an earlier build's profile or synced save). Saves copies it to the cloud and
       back by hand.
     - Streaming such a game works for its picture and sound and the client's keyboard and mouse; remote controllers do
       not reach it yet (NXRemote feeds nxnative's `dmhost` only).
2. **LAN streaming host** that speaks the Moonlight / GameStream protocol (as a Sunshine-class host), so
   [Nightjar](https://github.com/RamazanKara/nightjar) and vanilla Moonlight clients can pair with the Mac, list the
   games and stream them. A **Desktop** entry streams the whole screen.

## Build and run

```sh
./scripts/build-app.sh          # release build → build/NX Launcher+.app
open "build/NX Launcher+.app"
```

`CONFIG=debug ./scripts/build-app.sh` builds a debug bundle. Requires Xcode 27 / Swift 6 and SDL3 (`brew install sdl3`),
which the script copies into the app. Homebrew's SDL is built for the Mac it was installed on, so the bundle needs
that macOS version or later. The app icon is an Icon
Composer document, `Resources/AppIcon.icon`; `actool` compiles it into the bundle (Liquid Glass `Assets.car` plus
`AppIcon.icns`). Edit it in Xcode's Icon Composer.

At start, until it is allowed, NX Launcher+ asks for **Accessibility** (System Settings → Privacy & Security →
Accessibility): it puts MacNativeGames games in full screen, places streamed games on their display and drives the
desktop stream.

The first time streaming starts, macOS asks for:

- **Screen & System Audio Recording**: needed to capture the game's picture and sound.
- **Local Network**: needed so devices on your network can reach the host.

`build-app.sh` signs with a local self-signed identity that `scripts/setup-signing.sh` creates once. It lives in its
own keychain, `~/Library/Keychains/nxlauncherplus-signing.keychain-db`, with a generated password. Because every build
is signed by the same certificate, macOS keeps these permissions across rebuilds. `ADHOC=1 ./scripts/build-app.sh`
signs ad-hoc instead; macOS then asks for the permissions again after every rebuild.

## Streaming

1. Turn on **LAN Streaming** with the antenna button in the toolbar or in Settings → Streaming. While it is on, the
   app stays in the menu bar.
2. In Moonlight or Nightjar, the Mac appears automatically (mDNS `_nvstream._tcp`). You can also add its IP address.
3. Select it. The Mac shows a **Pair Device** panel; enter the PIN the client displays.
4. Pick **NX Launcher+** to get the big-screen library on the client and drive it with the client's controller (or
   arrows/Return/Esc): starting a game switches the same stream to the game, without reconnecting. Press Home/Guide
   (or the in-game menu's trigger) to return to the library while the game keeps running, and quit it there (Y); when the game quits,
   the stream returns to the library by itself. **End Stream** (in the top bar — ↑ from the action row — or in Settings → Streaming) ends the
   session from the library; a game started from it keeps running. A game's first start waits for macOS to verify the
   new build (often a minute or two): the library shows "Starting"/"Verifying", and the stream switches to the game,
   which comes to the front, as soon as its window is up. Quitting the NX Launcher+ app from the client (Nightjar's close, Moonlight's
   Quit) also quits the game started from it.
5. Or pick a game directly. The launcher starts it fullscreen (configurable) and streams that game's window and audio.
   - Quitting the game from the client (`/cancel`) quits the game on the Mac.
   - Disconnecting leaves the game running, so you can resume.

**Video and audio**
- Video: VideoToolbox HEVC (or H.264) in low-latency mode, with in-band parameter sets, IDR frames on request, and
  Reed-Solomon FEC (20 %, up to 4 blocks per frame), paced at about 80 % of gigabit.
- Audio: 48 kHz stereo Opus (AudioToolbox) at 5 or 10 ms, AES-128-CBC encrypted when the client asks for it, with
  4+2 FEC.
- Control: ENet with AES-GCM V2 envelopes (appversion `7.1.431.-1`).

**Input into games.** macOS has no public virtual-gamepad API. The launcher therefore starts a streamed game with
`libNXRemote.dylib` injected into its `dmhost` (`DYLD_INSERT_LIBRARIES`; the game builds are ad-hoc signed without
hardened runtime). The library listens on a Unix socket (`/tmp/nxlauncher-<uid>-<TitleID>.sock`) and calls the host's
own exported `dm_pad_set_player` / `dm_pad_players` / `dm_motion_set` / `dm_touch_set`.

| Client input | What the game receives |
|---|---|
| Controllers | Real analog Switch pads, up to 8 players. Face buttons follow position, as nxnative maps physical pads, or their labels with Swap A/B and X/Y on. Triggers → ZL/ZR, Start/Back → +/−. |
| Controller motion | Gyro and accelerometer of controllers that have them (DualSense, DualShock 4, Switch Pro, Joy-Con), for gyro aiming and motion controls. The host asks the client for them at 120 Hz (Sunshine's motion extension); the client must support it. |
| Keyboard | Player 1 with nxnative's default key map: WASD left stick, arrows D-pad (Shift+arrows right stick), J K U I = A B X Y, Q/E = L/R, Z/C = ZL/ZR, Return/Tab = +/−. |
| Mouse, touch, pen | The touchscreen. |

`DM_FOCUS_KEEP=1` keeps the game reading input while another app is in front.

## Layout

```
Sources/
  NXLauncherPlus/
    App/            SwiftUI app, menu bar extra, AppModel
    Library/        Game model, launcher.json settings, shared defaults and cloud saves, save places and copies
                    (SaveManager), play history, library watcher, runner
    UI/             Big-screen home, controller navigation, per-game settings and saves pages, Defaults settings,
                    streaming panels, pairing prompt
    Stream/
      Crypto/       host RSA identity and cert (openssl), DER/PEM, AES-ECB/CBC/GCM
      Net/          HTTP/1.1 + TLS server (Network.framework)
      Protocol/     NvHTTP (serverinfo, pairing, applist, launch), RTSP, ENet control, UDP endpoints,
                    video/audio packetizers
      Media/        ScreenCaptureKit capture, VideoToolbox and Opus encoders
      Input/        control-stream input parser, game sink (NXRemote), desktop sink (CGEvent)
  NXRemote/         the dylib injected into dmhost
  CEnet/            moonlight's ENet fork (MIT), vendored
  CNanors/          nanors Reed-Solomon (MIT), vendored
```

Host identity, uniqueid, paired clients and save backups are stored in `~/Library/Application Support/NXLauncherPlus/`.

## Not implemented yet

- HDR, AV1 and surround sound. Clients get SDR HEVC/H.264 and stereo.
- Rumble back to the client. nxnative's haptics sink, which brings an nxnative game's rumble to the Mac's SDL and Flydigi
  controllers, could carry it; the stream does not send it yet.
- Reference frame invalidation. Lost packets beyond FEC lead to an IDR request.
- Controllers on the **Desktop** entry. That would need a virtual HID device, and the entitlement for it is not
  available to ad-hoc apps. Keyboard and mouse work.
- Encrypted RTSP and encrypted video. These are optional for clients; the host advertises plaintext.
