local colors = require("colors")
local settings = require("settings")

local media = settings.media

local text_width = media.width - media.gap

-- Vertical split of the 32pt bar into two lines. The title sits above centre and
-- the artist below it, far enough apart that the descenders of one clear the
-- caps of the other and close enough that the two still read as one block.
local title_offset = 6
local artist_offset = -6

-- sketchybar has no notion of a text box, so these cannot be derived from
-- `text_width` — they are the character counts that fill it at each font size.
-- They are not what keeps long text out of the visualizer: sketchybar already
-- clips both lines to the item's width, verified with a slot-width run of Ws.
-- What they buy is that the overflow *scrolls* rather than being cut off dead,
-- via the `scroll_texts` default in default.lua, which only marquees a string
-- once it passes `max_chars`. So they are deliberately short: a cap too generous
-- for a wide title would leave the tail hard-clipped and unreachable.
local title_max_chars = 19
local artist_max_chars = 25

-- Right-anchored items lay out right-to-left in the order they are added, so the
-- gap is added first to end up between the readout and the visualizer.
sbar.add("item", "media.gap", { position = "right", width = media.gap })

-- One item holds both lines. sketchybar draws no multi-line label, but it does
-- draw an icon and a label per item, and `icon.width = 0` makes the icon take up
-- no horizontal space while still rendering — so the icon (the title) and the
-- label (the artist) both start at the item's left edge and are pulled apart
-- vertically by their own offsets. The icon is given the text font because it is
-- text here, not a glyph.
local now_playing = sbar.add("item", "media.now_playing", {
	position = "right",
	width = text_width,
	update_freq = media.poll_seconds,
	-- `when_shown`, the default from default.lua, stops an item updating while it
	-- is not drawn — and this item hides itself whenever nothing is playing, so
	-- under that default the first quiet moment would be permanent: no poll, no
	-- way back until a config reload. Verified by hiding the item and watching it
	-- stay hidden across several poll intervals.
	updates = true,
	icon = {
		font = {
			family = settings.font.text,
			style = settings.font.style_map["Bold"],
			size = settings.font_sizes.label_compact,
		},
		color = colors.media.title,
		width = 0,
		align = "left",
		y_offset = title_offset,
		max_chars = title_max_chars,
		padding_left = 0,
		padding_right = 0,
	},
	label = {
		font = {
			family = settings.font.text,
			style = settings.font.style_map["Bold"],
			size = settings.font_sizes.label_small,
		},
		color = colors.media.artist,
		width = text_width,
		align = "left",
		y_offset = artist_offset,
		max_chars = artist_max_chars,
		padding_left = 0,
		padding_right = 0,
	},
	padding_left = 0,
	padding_right = 0,
	drawing = false,
})

-- Nothing playing hides the whole item rather than blanking its text. The gap
-- item stays put either way, so the visualizer never moves when a track starts
-- or stops.
local function render(state, title, artist)
	if not state then
		now_playing:set({ drawing = false })
		return
	end

	local paused = state == "paused"
	now_playing:set({
		drawing = true,
		icon = {
			string = title,
			color = paused and colors.media.title_paused or colors.media.title,
		},
		label = {
			string = artist,
			color = paused and colors.media.artist_paused or colors.media.artist,
		},
	})
end

-- The helper prints state, title and artist on three lines, and prints nothing
-- when no player has a track. Three lines rather than one delimited line because
-- a track name may contain any separator character worth choosing, but never a
-- newline.
local function update()
	sbar.exec(settings.binaries.now_playing, function(output)
		local state, title, artist = (output or ""):match("^(%a+)\n([^\n]*)\n([^\n]*)")
		if not state or title == "" then
			render(nil)
		else
			render(state, title, artist)
		end
	end)
end

-- `routine` is the sender sketchybar stamps on the tick that `update_freq`
-- drives, and `forced` on a manual `--update`. Neither is a registered event, so
-- the subscribe call logs a stray "Event: 'routine' not found" and SbarLua
-- dispatches both callbacks locally all the same.
now_playing:subscribe({ "forced", "routine" }, update)

update()
