bin/audio_level: audio_level.m Info.plist ../sketchybar.h | bin
	clang -fobjc-arc -O3 -o $@ $< -framework Foundation -framework CoreAudio -framework AudioToolbox -framework Accelerate -Wl,-sectcreate,__TEXT,__info_plist,Info.plist
	codesign --force --sign - --identifier com.adam.sketchybar.audio-level $@

bin:
	mkdir bin
