local font = require("helpers.default_font")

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
	-- Two notches of the volume keys shorter than the 525 it started at: macOS
	-- moves the volume in sixteenths, so 525 * 14/16 trims exactly the length the
	-- idle volume meter gives to two key presses.
	width = 459,
	fps = 30,
	line_width = 2.0,
	-- Taller than the 22pt islands on purpose: this is free headroom inside the
	-- 32pt bar, and swing is the whole point of the visualizer. Going beyond ~30
	-- would mean growing bar_height, which also means bumping yabai's
	-- `external_bar all:0:46` to match.
	height = 30,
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
		audio_level = (os.getenv("CONFIG_DIR") or (os.getenv("HOME") .. "/.config/sketchybar"))
			.. "/helpers/event_providers/audio_level/bin/audio_level",
	},
}
