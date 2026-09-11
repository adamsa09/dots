local font = require("helpers.default_font")

local ui = {
	bar_height = 32,
	item_height = 22,
	item_corner_radius = 6,
	item_border_width = 0,
	item_image_corner_radius = 8,
}

-- The audio visualizer is a sketchybar `graph`, which retains exactly `width`
-- data points. At 30 redraws a second with 4 points each it advances 120
-- points/sec, so a 350pt graph holds just under three seconds of history --
-- enough that individual beats read as separate bulges scrolling leftwards.
local audio = {
	width = 350,
	fps = 30,
	points_per_frame = 4,
	line_width = 2.0,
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
