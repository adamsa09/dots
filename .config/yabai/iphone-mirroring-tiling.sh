#!/usr/bin/env sh

# iPhone Mirroring tiles only while it shares its space with exactly one other
# tiled window, giving the pair a split down the middle. At any other count it
# is popped out to floating, because the window reports can-resize=false and
# would otherwise sit at its fixed 406x890 inside whatever slot the bsp tree
# hands it, overlapping its neighbours.
#
# The tiled/floating switch is done by rewriting the window rule and re-applying
# it rather than with `window --toggle float`: toggling float back off clears
# the floating flag but leaves yabai treating the window as unmanaged (it is
# not resizable), so it never re-enters the bsp tree. Re-applying a manage=on
# rule is what actually inserts it.
#
# Driven by the window_* signals in yabairc.

app="iPhone Mirroring"
label="iphone_mirroring_manage"

windows=$(yabai -m query --windows 2>/dev/null) || exit 0

# "<on|off> <yes|no>": the manage state the window should have, and whether the
# window is currently in the wrong state and so needs the rule re-applied.
# Prints nothing when the app has no window.
state=$(printf '%s' "$windows" | jq -r --arg app "$app" '
  (map(select(.app == $app and .subrole == "AXStandardWindow")) | first) as $m
  | if $m == null then empty
    else
      ( map(select(
            .space == $m.space
            and .id != $m.id
            and .subrole == "AXStandardWindow"
            and (."is-minimized" | not)
            and (."is-sticky"   | not)
            and (."is-floating" | not)
        )) | length ) as $tiled
      | (if $tiled == 1 then "on" else "off" end) as $want
      | "\($want) \(if (($want == "off") == $m."is-floating") then "no" else "yes" end)"
    end
')

[ -n "$state" ] || exit 0

want=${state% *}
needs_apply=${state#* }

current=$(yabai -m rule --list | jq -r --arg l "$label" '
  .[] | select(.label == $l) | if .manage then "on" else "off" end
')

if [ "$current" != "$want" ]; then
  yabai -m rule --remove "$label" >/dev/null 2>&1
  yabai -m rule --add label="$label" app="^$app\$" manage="$want"
fi

[ "$needs_apply" = "yes" ] && yabai -m rule --apply

exit 0
