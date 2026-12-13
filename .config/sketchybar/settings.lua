local font = require("helpers.default_font")

local config_dir = os.getenv("CONFIG_DIR") or (os.getenv("HOME") .. "/.config/sketchybar")

local ui = {
	bar_height = 32,
	item_height = 22,
	item_corner_radius = 6,
	item_border_width = 0,
	item_image_corner_radius = 8,
}

-- The audio visualizer is a sketchybar `graph`, which retains exactly `width`
-- data points. The x axis is frequency, not time: every frame the helper pushes
-- a full `width` of points, replacing the whole line in place, so bass lives at
-- the left end and treble at the right and nothing scrolls.
local audio = {
	-- The right-hand safe area holds 459pt of line, and the now-playing readout
	-- to its left is carved out of that same budget rather than added beside it:
	-- `audio.width + media.width` is always 459, so the pair keeps ending exactly
	-- where the lone visualizer used to.
	--
	-- 328 keeps the quantisation the idle volume meter is built around. macOS
	-- moves the volume in sixteenths of the 525pt the line started at, so a width
	-- that is a whole number of those notches (525 * 10/16) means a volume key
	-- press still moves the meter by a whole notch.
	width = 328,
	fps = 30,
	line_width = 2.0,
	-- Taller than the 22pt islands on purpose: this is free headroom inside the
	-- 32pt bar, and swing is the whole point of the visualizer. Going beyond ~30
	-- would mean growing bar_height, which also means bumping yabai's
	-- `external_bar all:0:46` to match.
	height = 30,
}

-- The now-playing readout: the track title with its artist stacked underneath,
-- immediately left of the visualizer. `width` is the whole footprint, `gap` the
-- slice of it held empty against the visualizer so the two never crowd; the text
-- gets what is left. Widening this must narrow `audio.width` by the same amount.
local media = {
	width = 131,
	gap = 8,
	-- One `osascript` round trip costs ~40ms of CPU, so this is a compromise
	-- rather than a free number: three seconds is a lag you do not really notice
	-- on a track change while staying near a percent of one core.
	poll_seconds = 3,
}

local sizes = {
	icon = 13.0,
	icon_medium = 14.0,
	icon_large = 16.0,
	label = 13.0,
	label_compact = 12.0,
	label_small = 9.0,
	app = 14.0,
}

return {
	ui = ui,
	font_sizes = sizes,
	audio = audio,
	media = media,

	paddings = 3,
	group_padding = 5,

	font = font,
	label_font = {
		family = font.text,
		style = font.style_map["Bold"],
		size = sizes.label_compact,
	},
	binaries = {
		yabai = os.getenv("YABAI_BIN") or "/opt/homebrew/bin/yabai",
		audio_level = config_dir .. "/helpers/event_providers/audio_level/bin/audio_level",
		now_playing = config_dir .. "/helpers/now_playing.sh",
		open_windows = config_dir .. "/helpers/open_windows/bin/open_windows",
	},
}
