local colors = require("colors")
local settings = require("settings")

local audio = settings.audio

-- Anchored right so the yabai strip can stay hard-left and the middle of the
-- (transparent) bar is left clear for the Dock to pop up into.
local graph = sbar.add("graph", "audio.graph", audio.width, {
	position = "right",
	graph = {
		color = colors.audio.line_idle,
		fill_color = colors.transparent, -- line only, no filled area
		line_width = audio.line_width,
	},
	background = {
		height = settings.ui.item_height,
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
