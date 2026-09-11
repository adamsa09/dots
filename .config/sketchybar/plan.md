# Audio visualizer for sketchybar (bottom-right spectrum line)

## Step 0 — Write this plan into the repo

Copy this document verbatim to `/Users/adam/dots/.config/sketchybar/plan.md` so it lives alongside
the code it describes and is tracked in the dots repo. No `plan.md` exists anywhere under
`/Users/adam/dots` today, so this creates a new file rather than overwriting anything. Do this first,
before any code changes, so the plan is on disk even if implementation is interrupted.

## Context

The bar (`/Users/adam/dots/.config/sketchybar`) is a SbarLua config living at the **bottom** of the
screen: transparent (`colors.bar.bg = 0x00000000`), full display width, `height = 32`,
`y_offset = 6`, `margin = 8`. Today it contains only two item groups — `items/apple.lua` and
`items/yabai.lua` — and **every single item is `position = "left"`**. The entire right half of the
bar is empty and unclaimed.

The goal is a **plain white line that ripples with whatever audio the Mac is playing**, anchored to
the bottom-right, leaving a transparent gap in the middle that the Dock can pop up into.

The x axis is **frequency**: bass at the left end, treble at the right. Sections of the line bulge
independently according to the energy in their own band, so a kick swells the left while a hi-hat
flickers the right, and quiet parts of the spectrum stay flat. Nothing scrolls in from the edge.

### Layout: the simple fix wins — do not re-align the bar

The request floated "align sketchybar to the center". That is unnecessary. The bar already spans the
full display and is already fully transparent. sketchybar's `position = "right"` anchors items to the
right edge of that full-width bar, so left-anchored yabai items and a right-anchored visualizer
produce exactly the desired result — a wide, empty, transparent middle — with **zero changes to
`bar.lua`**:

```
┌──────────────────────────────────────────────────────────┐
│  [apple] [1 ▣▣] › [2 ▣]                    ╌╌╯╰╌╌╯ ╰╮╭╌╌╌ │
└──────────────────────────────────────────────────────────┘
   position = "left"        ↑ dock pops up here ↑   position = "right"
```

Do **not** touch `bar.lua`, and do **not** touch `external_bar all:0:46` in
`/Users/adam/.config/yabai/yabairc` — bar height is unchanged at 32, so that reservation stays correct.

### Decisions already made (do not revisit)

| Decision | Choice |
| --- | --- |
| Audio capture | CoreAudio **process tap** (`AudioHardwareCreateProcessTap`) — no drivers, no audio-routing changes |
| Appearance | **Bare white line, no island background** — ripples around the vertical centre, x axis is frequency |
| Idle behaviour | **Dim to ~30% white** when silent, full white when audio plays |

### Verified environment facts

- macOS **26.6.2**, `sketchybar-v2.24.0`, clang + ObjC available at `/usr/bin/clang`.
- SDK headers present: `CoreAudio.framework/Headers/{AudioHardwareTapping.h, CATapDescription.h}`.
- `sketchybar --help` confirms: `--add graph <name> <position> <width in points>` and
  `--push <name> <data point> ... <data point>` (multiple points per message — use this).
- `strings` on the sketchybar binary confirms the graph properties are `graph.color`,
  `graph.fill_color`, `graph.line_width`.
- SbarLua signatures confirmed from the error strings in `~/.local/share/sketchybar_lua/sketchybar.so`:
  `sbar.add("graph", <name>, <width:number>, <props:table>)` (3rd arg must be a number, 4th a table),
  `sbar.push(<name-or-item>, <values:table>)`, and `sbar.animate(<string>, <number>, <function>)`.
- `sketchybar --help` confirms the valid animation curves are
  `<linear|quadratic|tanh|sin|exp|circ>`, so the `"sin"` used below is valid.
- `helpers/init.lua` runs `(cd helpers && make)` on **every** config load, and
  `helpers/event_providers/makefile` fans out to subdirectories — so a new provider directory plus one
  line in that makefile is built automatically.
- `helpers/.gitignore` contains `bin`, so compiled binaries stay untracked. Good.
- `helpers/event_providers/sketchybar.h` is the mach-IPC client: `sketchybar(char* msg)` sends a
  command string directly to the bar and `exit(0)`s if the bar is gone. **Use it — never shell out.**
- `helpers/event_providers/cpu_load/` is the pattern to copy for makefile + argv + main-loop style.

---

## Step 1 — Create the audio capture helper

New directory: `helpers/event_providers/audio_level/`

### 1a. `helpers/event_providers/audio_level/Info.plist`

TCC requires a usage-description string for audio capture. Embedding a plist into the binary and
ad-hoc signing it gives the helper its **own** TCC identity, so the permission grant sticks to the
helper rather than to whichever terminal happened to launch it.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>com.adam.sketchybar.audio-level</string>
	<key>CFBundleName</key>
	<string>Sketchybar Audio Visualizer</string>
	<key>CFBundleVersion</key>
	<string>1.0</string>
	<key>NSAudioCaptureUsageDescription</key>
	<string>Sketchybar reads system audio levels to draw the waveform in the menu bar.</string>
</dict>
</plist>
```

### 1b. `helpers/event_providers/audio_level/makefile`

Mirror `cpu_load/makefile`, plus the plist section and ad-hoc signature:

```make
bin/audio_level: audio_level.m Info.plist ../sketchybar.h | bin
	clang -fobjc-arc -O3 -o $@ $< \
		-framework Foundation -framework CoreAudio -framework AudioToolbox \
		-framework Accelerate \
		-Wl,-sectcreate,__TEXT,__info_plist,Info.plist
	codesign --force --sign - --identifier com.adam.sketchybar.audio-level $@

bin:
	mkdir bin
```

Note for later: because the signature is ad-hoc, TCC keys the grant to the binary's cdhash. Editing
`audio_level.m` rebuilds the binary and **will re-trigger the permission prompt once**. That is
expected and acceptable; the makefile's dependency rule means untouched sources never rebuild.

### 1c. `helpers/event_providers/audio_level/audio_level.m`

Objective-C (ARC). Invocation signature, matching `cpu_load`'s argv style:

```
audio_level <graph-item-name> <event-name> <fps> <width-in-points>
# e.g.  audio_level audio.graph audio_state 30 525
```

**Structure:**

1. **Parse argv.** Require 5 args; print usage and `exit(1)` otherwise. Register the event once via
   `sketchybar("--add event '<event-name>'")`.

2. **Build the tap.**
   ```objc
   CATapDescription *desc = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
   desc.name = @"sketchybar-audio-level";
   desc.UUID = [NSUUID UUID];
   desc.muteBehavior = CATapUnmuted;      // never mute the user's audio
   desc.privateTap = YES;                 // hide from other apps' device lists
   AudioObjectID tapID = kAudioObjectUnknown;
   OSStatus err = AudioHardwareCreateProcessTap(desc, &tapID);
   ```
   If `err != noErr`, log a clear diagnostic (see step 5) and `exit(1)`.

3. **Build a private aggregate device wrapping the tap.** The aggregate needs a subdevice to supply
   its clock, and picking the right one is the single most delicate part of this file:

   - **Do not use the current default output device.** This machine's default output is often an
     AirPlay endpoint (`Echo Dot-4KV`, UID `CC-9E-A2-3D-17-A7:output`). Naming it here makes the
     aggregate inherit a clock it never supplies, and `AudioDeviceStart` then blocks forever in
     `mach_msg` — the helper hangs before it ever pushes a point.
   - **Do not go tap-only either** (empty `subdevices`, no `master`). That creates and starts without
     error and looks fine, but the IO proc never fires: `io_callbacks` stays pinned at 0 forever.
   - **Do clock off the built-in output.** Enumerate `kAudioHardwarePropertyDevices`, pick the one
     whose `kAudioDevicePropertyTransportType` is `kAudioDeviceTransportTypeBuiltIn` and that has
     output channels (`BuiltInSpeakerDevice`), and use it for both `master` and `subdevices`. The tap
     is global, so it still captures audio routed anywhere — Bluetooth and AirPlay included. The
     clock device and the listening device simply do not have to be the same thing.

   Assemble (key macro names verified against the SDK header; note these are plain C string literals,
   so they need an `@` prefix — `@kAudioAggregateDeviceNameKey`, not `(id)kAudio…`):
   ```objc
   @{ @kAudioAggregateDeviceNameKey:          @"sketchybar-audio-tap",
      @kAudioAggregateDeviceUIDKey:           [[NSUUID UUID] UUIDString],
      @kAudioAggregateDeviceMainSubDeviceKey: clockUID,   // built-in output, NOT the default output
      @kAudioAggregateDeviceIsPrivateKey:     @YES,
      @kAudioAggregateDeviceIsStackedKey:     @NO,
      @kAudioAggregateDeviceTapAutoStartKey:  @YES,
      @kAudioAggregateDeviceSubDeviceListKey: @[ @{ @kAudioSubDeviceUIDKey: clockUID } ],
      @kAudioAggregateDeviceTapListKey:       @[ @{ @kAudioSubTapDriftCompensationKey: @YES,
                                                    @kAudioSubTapUIDKey: desc.UUID.UUIDString } ] }
   ```
   Then `AudioHardwareCreateAggregateDevice(dict, &aggID)`.

4. **Start the IO proc.** Read the tap's format from `kAudioTapPropertyFormat` on `tapID` (an
   `AudioStreamBasicDescription`; it is Float32 and may be non-interleaved — handle both by walking
   `mBuffers` and using `mNumberChannels`). Then
   `AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, dispatch_queue, block)` and
   `AudioDeviceStart(aggID, procID)`.

5. **Inside the IO block — cheap work only.** Downmix every frame to mono and append it to a
   power-of-two circular sample buffer (`g_samples`, 16384 floats) with an atomic write index. That is
   all the realtime callback does. No FFT, no allocation, no locks: every bit of analysis happens on
   the pusher thread.

5b. **Analyse the spectrum on the pusher thread, once per frame.** The x axis of this visualizer is
   **frequency, not time** — bass at the left, treble at the right — so the display is a spectrum,
   not a history. Using Accelerate/vDSP:
   ```objc
   // most recent FFT_SIZE (2048) samples -> Hann window -> real FFT -> magnitudes
   vDSP_vmul(g_windowed, 1, g_window, 1, g_windowed, 1, FFT_SIZE);
   vDSP_ctoz((const DSPComplex *)g_windowed, 2, &split, 1, FFT_BINS);
   vDSP_fft_zrip(g_fft_setup, &split, 1, FFT_LOG2, kFFTDirection_Forward);
   split.imagp[0] = 0.0f;   // zrip packs Nyquist here; zero it so band 0 is pure DC
   vDSP_zvabs(&split, 1, g_magnitudes, 1, FFT_BINS);
   ```
   2048 samples at 48kHz is a ~43ms window with ~23Hz bins — fine enough to separate a kick from a
   bassline, short enough to still feel live.

   Then collapse 1024 bins into **48 log-spaced bands** between 40Hz and 15kHz. Log spacing is not
   optional: linear spacing would give half the display to 7–15kHz and cram the entire bass range
   into the first couple of points. Per band, take the peak magnitude, convert to dB, and add a
   **tilt** of `kTiltDbPerOctave` per octave above `kTiltPivotHz` — music has far more energy at the
   bottom, so without a tilt the bass end pins at full height and the treble end never moves.

5c. **Normalise against one shared reference, then apply per-band ballistics.**
   ```c
   // one reference for the WHOLE display, so the relative shape across frequency survives
   g_reference_db += (frame_max_db - g_reference_db) *
                     (frame_max_db > g_reference_db ? kReferenceAttack : kReferenceRelease);
   float target = clamp(1.0f + (raw_db[b] - g_reference_db) / kRangeDb, 0, 1);
   g_bands[b] += (target - g_bands[b]) * (target > g_bands[b] ? kBandAttack : kBandRelease);
   ```
   Two things matter here. **One shared reference, not per-band AGC**: normalising each band against
   its own history would make a near-silent treble band look as loud as the kick. And the reference
   **rises fast but falls very slowly (~20s)**, so the scale stays put instead of constantly
   re-normalising — that constant re-normalising is what made the earlier version feel hair-trigger.

5c2. **Score the transient separately from the sustained level.** This is what actually makes kicks
   prominent, and it is worth being explicit about why the obvious approach fails: a kick and the
   bassline underneath it occupy the *same bands*, so scoring a band purely on how much energy it
   holds makes the two look identical and the kick disappears. Each band therefore carries its own
   fast/slow envelope pair, and the gap between them - the onset - is scored separately:
   ```c
   g_band_fast[b] += (level - g_band_fast[b]) *
                     (level > g_band_fast[b] ? kBandFastAttack : kBandFastRelease);
   g_band_slow[b] += (level - g_band_slow[b]) * kBandSlowRate;
   float onset  = clamp((g_band_fast[b] - g_band_slow[b]) * kOnsetGain, 0, 1);
   float target = g_band_sustain_share[b] * level + g_band_onset_share[b] * onset;
   ```
   The shares are frequency-dependent. In the bass the onset dominates (0.85 onset / 0.40 sustain),
   so a held bass note only ever reaches 0.40 and the rest of the height is reserved for the attack
   of a kick. Elsewhere the sustained level dominates (0.85 sustain / 0.35 onset) so pads and hats
   read normally.

   Measured on a continuous 55Hz bassline with a kick every 0.75s, watching the bass region:

   | | bassline floor | kick peak | contrast |
   | --- | --- | --- | --- |
   | sustained level only | 0.85 | 0.92 | **0.07** |
   | with transient emphasis | 0.38 | 0.86 | **0.48** |

   Damping the mids alone could never have achieved this - it makes the kick relatively bigger than
   its neighbours, but does nothing to separate the kick from the bass it is sitting on.

5c3. **Detect beats as discrete events, and apply the gesture AFTER the ballistics.** The per-band
   onset above is a *continuous* number, which is why the bass end looked busy all the time and why a
   kick had no headroom left to stand out in. Those are one problem, not two: "less sensitive" and
   "more aggressive" stop competing once the bass is quiet by default and only a real hit lifts it.

   Spectral flux over a narrow kick band (40-120Hz), thresholded against its own running mean, with a
   refractory period so one kick cannot fire twice:
   ```c
   for (k in kick band) { float rise = mag[k] - prev_mag[k]; if (rise > 0) flux += rise; }
   bool beat = !silent && flux > g_flux_average * kFluxThreshold
                       && g_frames_since_beat >= kBeatRefractoryFrames;
   g_kick_env = beat ? 1.0f : g_kick_env * kKickDecay;
   g_flux_average += (flux - g_flux_average) * kFluxAvgRate;   // AFTER thresholding
   ```
   Only *rising* bins count: an onset is energy appearing, not energy present, so a sustained bass
   note contributes nothing. Update the running mean after thresholding, or a hit raises the bar it
   was just measured against.

   **The gesture must be applied after the band ballistics, never through them.** `kBandRelease` is
   deliberately slow (~0.33s) to stop the spectrum strobing, but that is far too slow for a
   percussive hit: at 120 BPM the band cannot fall between one kick and the next, which props the
   bass floor up and destroys the contrast the slam exists to create. This cost 0.42 of contrast when
   it was inside the loop. Overlay it into a separate render array instead:
   ```c
   float value = fmaxf(g_bands[b], g_kick_env * kBassSlamShare * g_band_bassness[b]);  // slam
   value *= 1.0f + kWholeLinePulse * g_kick_env;                                       // pulse
   ```
   In the bass a kick *claims* the height rather than adding to it, so the gesture is the same size
   every time regardless of the bassline underneath. Everything else swells in sympathy so the rhythm
   reads across the whole line rather than only in the left quarter.

   Measured live against a ~122 BPM track, watching the bass region:

   | | bass floor | peak | contrast |
   | --- | --- | --- | --- |
   | continuous onset only | 0.53 | 0.94 | 0.41 |
   | discrete beats, gesture inside ballistics | 0.47 | 0.93 | 0.46 |
   | discrete beats, gesture after ballistics | **0.13** | **1.00** | **0.87** |

   Detector locked to 116 BPM against the track's ~122. Bass/rest-of-line correlation +0.71, with the
   rest of the line swelling +69% on a slam, confirming the pulse tracks the beat.

   `kFluxThreshold` is the sensitivity dial and it is genuinely two-sided: 1.8 caught under half the
   beats (55 BPM effective), 1.4 over-fired at 181 BPM and the overlapping gestures pushed the floor
   back up to 0.22. 1.55 sits on the beat.

5d. **Damp the mids, leave the ends alone.** The movement worth watching lives at the two extremes -
   kick and bass at the bottom, hats and air at the top - while the mids carry vocals, guitars and
   pads that are playing more or less continuously. At equal sensitivity the middle of the line is
   never still and it drowns out the ends. So every band between `kBassEdgeHz` (200Hz) and
   `kTrebleEdgeHz` (4kHz) is damped, on a half-sine curve in log-frequency so there is a gentle
   shoulder rather than a step at the boundaries:
   ```c
   float mid = (here > low && here < high) ? sinf(M_PI * (here - low) / (high - low)) : 0.0f;
   g_band_weight[b] = 1.0f - (1.0f - kMidSensitivity) * mid;   // caps height,      1.00 -> 0.40
   g_band_gamma[b]  = 1.0f + (kMidGamma - 1.0f) * mid;         // caps sensitivity, 1.00 -> 2.20
   ```
   Apply the gamma *before* the weight. The exponent is the part that actually reduces
   *sensitivity* - it pushes small values down hard while leaving a genuinely loud passage nearly
   intact - and the weight then caps how tall the mids can get. Outside 200Hz-4kHz both are exactly
   1.0, so bass and treble are bit-for-bit unchanged.

   Measured with equal-amplitude tones: 70Hz reaches 0.99 and 6kHz reaches 0.91, while 800Hz only
   reaches 0.16-0.25. On flat-spectrum white noise the line visibly dips through the middle.

6. **Build the line and push the whole thing.** The line is a carrier sine whose *local* amplitude is
   the interpolated band envelope. That is what makes it read as one continuous wire that bulges
   where there is energy and lies flat where there is none:
   ```c
   float envelope = lerp(g_bands[b0], g_bands[b0 + 1], frac);   // smooth across 48 bands
   float carrier  = sinf(2.0f * M_PI * kCarrierCycles * t + carrier_phase);
   float value    = 0.5f + kMaxSwing * envelope * carrier;
   ```
   `carrier_phase` drifts at `kCarrierDriftHz` so the wave shimmers rather than standing still.

   Push **all `width` values in a single message**. Pushing exactly `width` points advances the
   graph's ring buffer by a full lap, which replaces the entire line in place — that is what stops it
   scrolling in from the right edge:
   ```c
   snprintf(push_message, cap, "--push %s", graph_name);   // then " %.3f" per point
   sketchybar(push_message);
   ```

6b. **Skip the push when the line is already flat.** The bar runs all day; do not spend a 525-point
   message and a full graph redraw 30 times a second describing a flat line. Send the first frame of
   silence so the line actually lands flat, then skip until there is something to draw. Measured: this
   takes sketchybar from ~8.6% CPU to **0.0%** while nothing is playing.

7. **Idle/active event, with hysteresis.** Track a rolling max level. Consider audio *active* when
   level > 0.08, and *idle* only after it has stayed below that for ~1.5 s. Fire the event **only on
   transitions**, never every frame:
   ```c
   snprintf(msg, sizeof(msg), "--trigger %s active='%d'", event_name, is_active);
   sketchybar(msg);
   ```

8. **Follow output-device changes.** Register an `AudioObjectPropertyListenerBlock` on
   `kAudioHardwarePropertyDefaultSystemOutputDevice`; on change, tear down and rebuild the aggregate
   device. (The user switches between `G2411P`, `MacBook Air Speakers`, and `Echo Dot-4KV`, so this
   matters in practice.)

9. **Clean teardown — this one is important.** Install `SIGINT`/`SIGTERM` handlers that run
   `AudioDeviceStop` → `AudioDeviceDestroyIOProcID` → `AudioHardwareDestroyAggregateDevice` →
   `AudioHardwareDestroyProcessTap`. Without this, every sketchybar reload leaks a private aggregate
   device and they pile up in CoreAudio. The `sketchybar()` helper already `exit(0)`s when the bar
   dies, so route that through an `atexit()` handler too.

10. **Logging.** Append fatal errors and the `OSStatus` to `/tmp/sketchybar_audio_level.log` with a
    timestamp before exiting — stdout/stderr from a sketchybar-spawned child is invisible otherwise,
    and this log is the only debugging surface.

### 1d. Register the provider

`helpers/event_providers/makefile` — add one line:

```make
all:
	(cd cpu_load && $(MAKE))
	(cd audio_level && $(MAKE))
```

---

## Step 2 — Add settings and colors

**`settings.lua`** — add an `audio` table next to the existing tables (keeps magic numbers out of the
item file, matching how `ui`/`font_sizes` are already factored):

```lua
local audio = {
	width = 525,            -- graph width in points; also the number of data points retained
	fps = 30,               -- full-line redraws per second
	line_width = 2.0,
	height = 30,            -- taller than the 22pt islands; free headroom in the 32pt bar
}
```
Export it from the returned table, and add
`audio_level = os.getenv("CONFIG_DIR") .. "/helpers/event_providers/audio_level/bin/audio_level"`
to the existing `binaries` table (which already holds `yabai`).

**`colors.lua`** — add, after `colors.island_active`:

```lua
-- The waveform is drawn bare on the transparent bar, so its own alpha is the
-- only thing distinguishing "playing" from "silent".
colors.audio = {
	line = colors.white,
	line_idle = colors.with_alpha(colors.white, 0.3),
}
```

---

## Step 3 — Create `items/audio.lua`

Follow the file conventions in `items/yabai.lua`: tabs, `local x = require(...)` header block,
`snake_case` locals, dotted item names, full-sentence comments explaining *why*.

```lua
local colors = require("colors")
local settings = require("settings")

local audio = settings.audio

-- Anchored right so the yabai strip can stay hard-left and the middle of the
-- (transparent) bar is left clear for the Dock to pop up into.
local graph = sbar.add("graph", "audio.graph", audio.width, {
	position = "right",
	graph = {
		color = colors.audio.line_idle,
		fill_color = colors.transparent,   -- line only, no filled area
		line_width = audio.line_width,
	},
	background = {
		height = settings.ui.item_height,
		color = colors.transparent,        -- bare line, no island
		border_width = 0,
		corner_radius = 0,
	},
	label = { drawing = false },
	icon = { drawing = false },
	padding_left = 0,
	padding_right = 0,
	updates = true,
})

sbar.add("item", "audio.right.padding", { position = "right", width = 5 })

-- The helper only fires this on active/idle transitions, so animating here is cheap.
graph:subscribe("audio_state", function(env)
	sbar.animate("sin", 15, function()
		graph:set({
			graph = { color = env.active == "1" and colors.audio.line or colors.audio.line_idle },
		})
	end)
end)

-- Restart cleanly on every config reload so reloads do not stack up tap processes.
sbar.exec(string.format(
	"killall audio_level >/dev/null 2>&1; %s audio.graph audio_state %d %d",
	settings.binaries.audio_level,
	audio.fps,
	audio.points_per_frame
))
```

Then **`items/init.lua`**:

```lua
require("items.apple")
require("items.yabai")
require("items.audio")
```

---

## Step 4 — Grant the audio permission

1. Build and run the helper once by hand so any failure is visible immediately:
   ```sh
   cd /Users/adam/dots/.config/sketchybar/helpers && make
   ./event_providers/audio_level/bin/audio_level audio.graph audio_state 30 4
   ```
2. macOS should show **"… would like to record this computer's audio"**. Approve it.
3. Reload the bar: `sketchybar --reload`
4. If no prompt ever appeared and `/tmp/sketchybar_audio_level.log` shows a non-zero `OSStatus`
   (typically `1751479661` / `'!pri'`, meaning permission denied), add the helper manually:
   **System Settings → Privacy & Security → System Audio Recording Only → `+`**, then press
   `Cmd+Shift+G` and paste
   `/Users/adam/dots/.config/sketchybar/helpers/event_providers/audio_level/bin/audio_level`.
   Then `sketchybar --reload`.

---

## Step 5 — Verification

1. **Helper runs and stays up:** `pgrep -fl audio_level` returns one process (exactly one — not one
   per reload).
2. **Data is flowing:** `sketchybar --query audio.graph` shows the item with `graph.color` and the
   expected width; while music plays, run it twice a second apart and confirm the item is present and
   `drawing` is on.
3. **Frequency axis (the decisive test):** play an exponential sweep from 50Hz to 12kHz and watch
   where the bulge sits. It must march monotonically from the left end to the right end over the
   sweep. Measured: peak position moved 0 → 424 of 525 points across a 12s sweep.
4. **Independent regions:** play a track alternating an isolated 70Hz tone on the beat with an
   isolated 6kHz tone off the beat. The left and right ends must bulge in anti-phase with a flat gap
   between them — that is the "some sections wave, others stay flat" behaviour.
5. **Visual check while silent:** pause. Within ~1.5 s the line should settle flat and dim to ~30%
   opacity, and `top` should show sketchybar back at ~0% CPU (the flat-line push skip).
5. **Layout check:** confirm the yabai workspace strip is still hard-left, the visualizer is hard-right,
   and the middle of the bar is empty — then move the mouse to the bottom edge and confirm the Dock
   still pops up into that gap without colliding with either group.
6. **Output-device switch:** change output (Speakers → G2411P or the Echo Dot) in Control Centre while
   audio plays; the waveform should recover within a second or two rather than going permanently flat.
7. **Reload hygiene:** run `sketchybar --reload` three times, then check
   `system_profiler SPAudioDataType | grep -c "sketchybar-audio-tap"` — it must not grow. Also re-check
   `pgrep -fl audio_level` still shows exactly one process.
8. **Bar geometry unchanged:** confirm `bar.lua` and `~/.config/yabai/yabairc`'s `external_bar all:0:46`
   were never modified, and that yabai window placement is unchanged.
9. **No log errors:** `cat /tmp/sketchybar_audio_level.log` should be empty or contain only startup info.

### Tuning knobs

In `settings.lua`:

- Line too short / too long → `width` (525 today). The x axis is frequency, so a wider line simply
  spreads the same 40Hz–15kHz across more pixels; it does not show "more history".
- Not enough swing → `height` (30 today). Anything up to ~30 is free headroom inside the existing
  32pt bar and changes nothing else. Going beyond that means raising `ui.bar_height` in
  `settings.lua` **and** bumping `external_bar all:0:46` in `~/.config/yabai/yabairc` to match,
  or windows will sit underneath the bar.

In `audio_level.m`, top of file:

- **Not selective enough** (everything moves at once) → lower `kRangeDb`, so only bands near the
  reference reach full height. Raise it to make more of the spectrum visible at once.
- **Too twitchy / too hair-trigger** → `kReferenceRelease` is the big one; making it smaller holds the
  scale still for longer. Then `kBandRelease` for how long each bulge lingers.
- **Misses small bass kicks** → raise `kBandAttack` toward 1.0, and lower `kRangeDb` so a modest kick
  still covers a visible fraction of the height.
- **Bass dominates / treble never moves** → `kTiltDbPerOctave` (3 dB/oct today) and `kTiltPivotHz`.
- **Mids too busy / too dead** → `kMidSensitivity` (0.40 = how tall mids may get at the centre of the
  damped range) and `kMidGamma` (2.2 = how hard quiet mid signals are pushed down). Set both to 1.0
  to disable mid damping entirely. `kBassEdgeHz` / `kTrebleEdgeHz` (200Hz / 4kHz) move the boundaries
  of the protected bass and treble regions.
- **Frequency span** → `kFreqMin` / `kFreqMax`. `NUM_BANDS` (48) sets how many independent regions
  the line has.
- **Beat firing too often / not often enough** → `kFluxThreshold` (1.55). Two-sided: too high misses
  beats, too low over-fires and the overlapping gestures raise the floor and *reduce* contrast.
  `kBeatRefractoryFrames` (4) stops one kick firing twice.
- **Slam too brief / too long** → `kKickDecay` (0.80 ≈ 430ms, near the top for ~100ms). Below ~0.78
  the peak lasts a single frame and is hard to see at 30fps.
- **Beat should spread more or less along the line** → `kWholeLinePulse` (0.35). Zero makes it a
  bass-only slam.
- **Bass floor between kicks** → `kSustainShareBass` (0.10) and `kOnsetShareBass` (0.15). These are
  deliberately low: the discrete slam supplies the punch, so the continuous terms only need to keep
  the bass from looking dead.
- **Ripple too dense or too sparse** → `kCarrierCyclesBass` (6) and `kCarrierCyclesTreble` (24),
  interpolated along x so the bass end swells slowly and the treble end shimmers. A kick drawn as
  tight ripples reads as fuzz; the same amplitude drawn as one slow swell reads as a thump.
  `kCarrierDriftHz` is the slow shimmer; set it to 0 for a standing wave.
- **Treble competing with the kick** → `kTrebleSwing` (0.65 = treble caps at 65% of the bass end's
  height, so a kick is always the tallest event on the line).
- **Wave too tall / too shallow** → `kMaxSwing` (0.45 nearly fills the 22pt item height).

## Files touched

| File | Change |
| --- | --- |
| `helpers/event_providers/audio_level/audio_level.m` | new — CoreAudio process tap → mach IPC pusher |
| `helpers/event_providers/audio_level/Info.plist` | new — TCC usage description |
| `helpers/event_providers/audio_level/makefile` | new — mirrors `cpu_load/makefile`, + Accelerate + sign step |
| `helpers/event_providers/makefile` | one added line |
| `items/audio.lua` | new — right-anchored graph item |
| `items/init.lua` | one added `require` |
| `settings.lua` | `audio` table + `binaries.audio_level` |
| `colors.lua` | `colors.audio` table |
| `bar.lua`, `~/.config/yabai/yabairc` | **unchanged — intentionally** |
