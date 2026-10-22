local settings = require("settings")

local colors = {
	black = 0xff181819,
	white = 0xffe2e2e3,
	red = 0xfffc5d7c,
	green = 0xff9ed072,
	blue = 0xff76cce0,
	yellow = 0xffe7c664,
	orange = 0xfff39660,
	magenta = 0xffb39df3,
	grey = 0xff7f8490,
	-- Secondary text that has to read on top of a grey island: still a step down
	-- from white, but far lighter than `grey`, which vanishes into the island.
	light_grey = 0xffc8c9cc,
	transparent = 0x00000000,

	bar = {
		bg = 0x00000000,
		border_color = 0x00000000,
		blur = 12,
	},
	popup = {
		bg = 0x00000000,
		border = 0xff7f8490,
	},
	-- A mid grey rather than a tint of white, so the islands still separate from a
	-- light wallpaper instead of washing out into it.
	item_container_bg = 0x8c8c8c8c,
	item_container_border_bg = 0x40e2e2e3,

	with_alpha = function(color, alpha)
		if alpha > 1.0 or alpha < 0.0 then
			return color
		end
		return (color & 0x00ffffff) | (math.floor(alpha * 255.0) << 24)
	end,
}

colors.island = {
	color = colors.item_container_bg,
	height = settings.ui.item_height,
	corner_radius = settings.ui.item_corner_radius,
	border_width = settings.ui.item_border_width,
	border_color = colors.item_container_border_bg,
}

-- Brighter, still-monochrome variant used to mark the currently focused
-- workspace so it stands out from the rest without breaking the palette.
colors.island_active = {
	color = colors.with_alpha(0xff8c8c8c, 0.75),
	border_color = colors.with_alpha(colors.white, 0.5),
	border_width = 1,
}

-- The waveform is drawn bare on the transparent bar, so alpha is the only thing
-- carrying state. While audio plays the whole line is opaque white; while idle
-- the line is flat and doubles as a volume meter, opaque for the leading
-- volume-sized fraction of its width and `line_idle` for the rest.
colors.audio = {
	line = colors.white,
	line_idle = colors.with_alpha(colors.white, 0.3),
}

-- The now-playing readout leans on weight rather than hue, like the rest of the
-- bar: the title takes the plain white and the artist drops to grey underneath
-- it, so the pair reads as one block with an obvious top line. A paused track
-- stays on screen, since it is still what the player is holding, but both lines
-- dim so the bar never claims something is playing when it is not.
colors.media = {
	title = colors.white,
	artist = colors.light_grey,
	title_paused = colors.with_alpha(colors.white, 0.45),
	artist_paused = colors.with_alpha(colors.light_grey, 0.55),
}

return colors
