local colors = require("colors")
local settings = require("settings")

local audio = settings.audio

-- Anchored right so the yabai strip can stay hard-left and the middle of the
-- (transparent) bar is left clear for the Dock to pop up into.
local graph = sbar.add("graph", "audio.graph", audio.width, {
	position = "right",
	graph = {
		color = colors.audio.line,
		fill_color = colors.transparent, -- line only, no filled area
		line_width = audio.line_width,
	},
	background = {
		height = audio.height,
		color = colors.transparent, -- bare line, no island
		border_width = 0,
		corner_radius = 0,
	},
	label = { drawing = false },
	icon = { drawing = false },
	padding_left = 0,
	padding_right = 0,
	updates = true,
})

-- While idle the helper holds the graph perfectly flat, so the line can be
-- handed over to a volume meter drawn as two abutting rules of exactly the
-- graph's own line width: the leading `volume` fraction at full opacity and the
-- remainder at the idle baseline. Together they always span `audio.width`, and a
-- hidden item takes no space, so swapping between the graph and the meter never
-- moves anything else in the bar.
--
-- Right-anchored items lay out right-to-left in the order they are added, so the
-- baseline segment is added first to end up on the *right* of the lit one.
local function meter_segment(name, color)
	return sbar.add("item", name, {
		position = "right",
		drawing = false,
		width = 0,
		padding_left = 0,
		padding_right = 0,
		label = { drawing = false },
		icon = { drawing = false },
		-- A background rule and the graph's stroke are centred differently, so
		-- without this nudge the meter sits a point and a half below the line it
		-- stands in for and the swap visibly jumps. Measured against a screenshot
		-- of both states; offsets land on whole points, so this is as close as the
		-- two can get (half a point, one retina pixel).
		y_offset = 1,
		background = {
			height = audio.line_width,
			color = color,
			border_width = 0,
			corner_radius = 0,
		},
	})
end

local meter_rest = meter_segment("audio.volume.rest", colors.audio.line_idle)
local meter_lit = meter_segment("audio.volume.lit", colors.audio.line)

sbar.add("item", "audio.right.padding", { position = "right", width = 5 })

-- Start assuming the meter is full: the first volume reading lands a moment
-- later, and a reload should not flash a shorter line than it settles on.
local is_active = false
local volume = 1.0

local function render()
	local lit = math.floor(volume * audio.width + 0.5)
	local rest = audio.width - lit

	-- A zero-width segment is hidden outright rather than set to width 0, so a
	-- stray background edge cannot show up at either end of the meter.
	graph:set({ drawing = is_active })
	meter_lit:set({ drawing = not is_active and lit > 0, width = lit })
	meter_rest:set({ drawing = not is_active and rest > 0, width = rest })
end

-- Both segments are animated inside one block, so they run on the same curve for
-- the same number of frames and the split slides along a line that stays exactly
-- `audio.width` wide the whole way. Short enough to keep up with a held volume
-- key, which re-targets the animation from wherever it currently is.
local function render_animated()
	sbar.animate("sin", 10, render)
end

-- The helper only fires this on active/idle transitions. Showing and hiding
-- cannot be animated, so this path snaps.
graph:subscribe("audio_state", function(env)
	is_active = env.active == "1"
	render()
end)

graph:subscribe("volume_change", function(env)
	volume = math.max(0.0, math.min(1.0, (tonumber(env.INFO) or 100) / 100.0))
	if is_active then
		render()
	else
		render_animated()
	end
end)

-- volume_change only reports changes, so seed the current level on load.
sbar.exec("osascript -e 'output volume of (get volume settings)'", function(output)
	local level = tonumber((output or ""):match("%d+"))
	if level then
		volume = math.max(0.0, math.min(1.0, level / 100.0))
		render()
	end
end)

render()

-- Restart cleanly on every config reload so reloads do not stack up tap processes.
sbar.exec(string.format(
	"killall audio_level >/dev/null 2>&1; %s audio.graph audio_state %d %d",
	settings.binaries.audio_level,
	audio.fps,
	audio.width
))
