#!/usr/bin/env bash
#
# Prints the currently loaded track as three lines — state, title, artist — or
# nothing at all when no player has a track. `state` is "playing" or "paused".
#
# sketchybar ships a `media_change` event, and it would be the obvious source
# here, but it is backed by the private MediaRemote framework that macOS 15.4
# closed off to unentitled processes. On this machine (macOS 26) it never fires;
# verified by subscribing a probe item to it and toggling playback. AppleScript
# is what is left, which scopes the widget to players that script their
# transport: Spotify and Music.
#
# Every `tell` is guarded by `application "X" is running`, because a bare `tell`
# *launches* the app. The bar polls this script all day, so an unguarded `tell`
# would mean Music opening itself moments after login.
#
# A player that is actually playing wins over one that is merely paused, so a
# paused Spotify in the background cannot mask a track playing in Music.

osascript <<'APPLESCRIPT'
set playing_line to ""
set paused_line to ""

if application "Spotify" is running then
	try
		tell application "Spotify"
			set pstate to player state as text
			set track_lines to (name of current track) & linefeed & (artist of current track)
			if pstate is "playing" then
				set playing_line to "playing" & linefeed & track_lines
			else if pstate is "paused" then
				set paused_line to "paused" & linefeed & track_lines
			end if
		end tell
	end try
end if

if playing_line is "" and application "Music" is running then
	try
		tell application "Music"
			set pstate to player state as text
			set track_lines to (name of current track) & linefeed & (artist of current track)
			if pstate is "playing" then
				set playing_line to "playing" & linefeed & track_lines
			else if pstate is "paused" and paused_line is "" then
				set paused_line to "paused" & linefeed & track_lines
			end if
		end tell
	end try
end if

if playing_line is not "" then return playing_line
return paused_line
APPLESCRIPT
