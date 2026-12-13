FONTS := $(HOME)/Library/Fonts
LOCAL_FONT := $(FONTS)/sketchybar-app-font-local.ttf

all: $(LOCAL_FONT)
	(cd event_providers && $(MAKE)) >/dev/null
	(cd open_windows && $(MAKE)) >/dev/null

# The Homebrew app font plus the glyphs in app_font_local/ (see build.py there).
$(LOCAL_FONT): $(FONTS)/sketchybar-app-font.ttf app_font_local/build.py $(wildcard app_font_local/*.svg)
	/usr/bin/python3 app_font_local/build.py $< $@
