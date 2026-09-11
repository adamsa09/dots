# Audio visualizer for sketchybar (bottom-right oscilloscope line)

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

The goal is a **plain white line that oscillates with whatever audio the Mac is playing**, anchored
to the bottom-right, leaving a transparent gap in the middle that the Dock can pop up into.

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
| Appearance | **Bare white line, no island background** — oscillates around the vertical centre |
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
audio_level <graph-item-name> <event-name> <fps> <points-per-frame>
# e.g.  audio_level audio.graph audio_state 30 4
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

5. **Inside the IO block — cheap work only.** Slice the incoming frames into sub-blocks of roughly
   `sampleRate / (fps * points_per_frame)` frames (≈400 frames at 48 kHz / 30 fps / 4 points).
   For each sub-block compute RMS across all channels, then map to a 0–1 level on a **dB** scale —
   a linear RMS scale looks dead:
   ```c
   float db    = 20.0f * log10f(fmaxf(rms, 1e-7f));   // -140 .. 0
   float level = (db + 60.0f) / 60.0f;                // -60 dBFS floor
   level = fminf(fmaxf(level, 0.0f), 1.0f);
   ```
   Apply a decay so the line falls smoothly instead of snapping:
   `level = fmaxf(level, prev_level * 0.85f); prev_level = level;`
   Write each resulting level into a **lock-free single-producer/single-consumer ring buffer**
   (plain `float` array + `atomic_uint` read/write indices). Never call `sketchybar()`, allocate, or
   take a lock inside the IO block.

5b. **Turn loudness into a beat, not a volume reading.** Driving the wave from the absolute level
   does not work: music is mastered near the top of the scale, so the line pins at full swing for the
   whole song and a constant tone looks identical to a drum break. Keep two envelopes on the same
   signal and draw the *gap* between them:
   ```c
   // fast: snaps up on a transient, falls back over ~150ms -> one bulge per kick
   g_fast_env += (level - g_fast_env) * (level > g_fast_env ? kFastAttack : kFastRelease);
   // slow: drifts over ~2s -> "how loud is this song generally"
   g_slow_env += (level - g_slow_env) * kSlowRate;

   float beat = clamp((g_fast_env - g_slow_env) * kBeatGain, 0, 1);
   float amplitude = clamp(kBaselineShare * g_slow_env + kBeatShare * beat, 0, 1);
   ```
   On a steady tone the two envelopes converge, `beat` collapses to zero, and the amplitude settles at
   `kBaselineShare * level` (~0.17 for a loud tone) — a gentle ripple. On a 120 BPM track it swings
   between ~0.2 and 1.0 once per beat. Normalising against the song's own average is also what makes a
   quiet track and a loud track animate by the same amount. Push `amplitude`, not `level`, to the ring.

6. **The pusher loop (main thread), `fps` times per second.** Drain up to `points_per_frame`
   amplitudes from the ring (pad with the last known value if the ring is short) and trace a
   **running oscillator** centred on `0.5`, with the beat amplitude driving both how far it swings and
   how fast it ripples:
   ```c
   float wiggle_hz = kBaseWiggleHz + amplitude * kLevelWiggleHz;   // 5 Hz .. 12 Hz
   phase += 2.0f * M_PI * wiggle_hz / (fps * points_per_frame);
   float y = 0.5f + kMaxSwing * amplitude * sinf(phase);           // kMaxSwing = 0.45
   ```
   Silence therefore parks the line flat at `0.5`, dead centre.

   > **Do not flip the sign per point instead.** The first implementation used
   > `y = 0.5 + sign * 0.5 * level` with `sign` alternating every point. That puts adjacent samples
   > at opposite extremes, and at 140pt wide the graph draws it as a picket fence of vertical bars —
   > the stock "audio wave" bar-graph look, not a line. Advancing a phase keeps neighbouring points
   > close together, which is what makes it render as a single wiggling line.

   Batch all points into **one** message:
   ```c
   snprintf(msg, sizeof(msg), "--push %s %.4f %.4f %.4f %.4f", graph_name, y0, y1, y2, y3);
   sketchybar(msg);
   ```
   Build the value list with a loop so `points-per-frame` stays configurable.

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
	width = 350,            -- graph width in points; also the number of data points retained
	fps = 30,               -- sketchybar redraws per second
	points_per_frame = 4,   -- data points per redraw -> 120 points/sec -> ~2.9s to traverse
	line_width = 2.0,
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
3. **Visual check with audio:** play something (Spotify / a YouTube tab) and watch the bottom-right —
   the line should be full-white and visibly oscillating around the vertical centre.
4. **Visual check while silent:** pause. Within ~1.5 s the line should settle flat and dim to ~30%
   opacity.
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

### Tuning knobs, all in `settings.lua`

- Wave too slow/fast across the bar → `points_per_frame` (higher = faster scroll).
- Too jumpy or too sluggish → the `0.85` decay factor and the `-60.0f` dB floor in `audio_level.m`.
- Want a filled waveform instead of a bare line → set `graph.fill_color` in `items/audio.lua` to
  `colors.with_alpha(colors.white, 0.15)`.
- Wiggle too dense or too sparse across the width → `kBaseWiggleHz` / `kLevelWiggleHz` in
  `audio_level.m`. These set the ripple in Hz, so widening the graph shows proportionally more cycles
  unless they come down too.
- Beats not punchy enough / too twitchy → `kBeatGain` (how big a gap counts as a full beat),
  `kFastRelease` (how long each bulge lasts), `kSlowRate` (how fast it re-normalises to the song).
- Steady passages too dead or too busy → `kBaselineShare` vs `kBeatShare`.
- Wave too tall or too shallow → `kMaxSwing` in `audio_level.m` (0.45 nearly fills the 22pt height).
- Want a bottom-anchored level meter instead of a wiggling line → in `audio_level.m` step 6,
  push `level` directly instead of the oscillator expression.

## Files touched

| File | Change |
| --- | --- |
| `helpers/event_providers/audio_level/audio_level.m` | new — CoreAudio process tap → mach IPC pusher |
| `helpers/event_providers/audio_level/Info.plist` | new — TCC usage description |
| `helpers/event_providers/audio_level/makefile` | new — mirrors `cpu_load/makefile` + sign step |
| `helpers/event_providers/makefile` | one added line |
| `items/audio.lua` | new — right-anchored graph item |
| `items/init.lua` | one added `require` |
| `settings.lua` | `audio` table + `binaries.audio_level` |
| `colors.lua` | `colors.audio` table |
| `bar.lua`, `~/.config/yabai/yabairc` | **unchanged — intentionally** |
