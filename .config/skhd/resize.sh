#!/usr/bin/env bash
# Resize the focused yabai window by growing/shrinking its width (h) or
# height (v). Picks whichever edge is actually an internal split border
# (not the screen edge), so windows on either side resize correctly.
#
# Usage: resize.sh grow|shrink [h|v] [amount]

set -euo pipefail

dir="${1:-}"
axis="${2:-h}"
amount="${3:-20}"

case "$dir" in
  grow)   sign=1 ;;
  shrink) sign=-1 ;;
  *) echo "usage: resize.sh grow|shrink [h|v] [amount]" >&2; exit 1 ;;
esac

case "$axis" in
  h) pos=x; size=w; near=left; far=right ;;
  v) pos=y; size=h; near=top;  far=bottom ;;
  *) echo "usage: resize.sh grow|shrink [h|v] [amount]" >&2; exit 1 ;;
esac

# Build "edge:dx:dy" for the active axis.
arg() {
  if [ "$axis" = h ]; then echo "$1:$2:0"; else echo "$1:0:$2"; fi
}

win=$(yabai -m query --windows --window)
win_p=$(jq -r ".frame.$pos" <<<"$win")
win_s=$(jq -r ".frame.$size" <<<"$win")
display_id=$(jq -r '.display' <<<"$win")

display=$(yabai -m query --displays --display "$display_id")
disp_p=$(jq -r ".frame.$pos" <<<"$display")
disp_s=$(jq -r ".frame.$size" <<<"$display")

# Tolerance covers padding, gaps and (vertically) the menu/status bar.
tolerance=60
touches_near=$(awk -v a="$win_p" -v b="$disp_p" -v t="$tolerance" 'BEGIN{print (a<=b+t)?1:0}')
touches_far=$(awk -v ap="$win_p" -v as="$win_s" -v bp="$disp_p" -v bs="$disp_s" -v t="$tolerance" \
  'BEGIN{print ((ap+as)>=(bp+bs-t))?1:0}')

delta=$((sign * amount))
neg_delta=$(( -1 * sign * amount ))

if [ "$touches_near" = "1" ] && [ "$touches_far" = "1" ]; then
  # Spans the whole display on this axis — nothing to resize against.
  exit 0
fi

if [ "$touches_near" = "1" ]; then
  yabai -m window --resize "$(arg "$far" "$delta")"
elif [ "$touches_far" = "1" ]; then
  yabai -m window --resize "$(arg "$near" "$neg_delta")"
else
  # Middle: has borders on both sides.
  yabai -m window --resize "$(arg "$far" "$delta")"
  yabai -m window --resize "$(arg "$near" "$neg_delta")"
fi
