OBJC = clang
OBJCFLAGS = -O2 -fobjc-arc
CFLAGS = -O2 -Wall -Wextra
CPPFLAGS = -D_POSIX_C_SOURCE=200809L

.PHONY: all toys
all: termhost msgeq7 toys

termhost: termhost.m AppletHelp.m AppletHelp.h HelpProbe.c HelpProbe.h AppletProfiles.inc
	$(CC) $(CPPFLAGS) $(CFLAGS) -c HelpProbe.c -o HelpProbe.o
	$(OBJC) $(OBJCFLAGS) termhost.m AppletHelp.m HelpProbe.o -o $@ -framework Cocoa -framework Metal -framework MetalKit -framework CoreText -framework CoreGraphics -framework CoreFoundation

pixelwake: pixelwake.c stb_image.h circle_geometry.h
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ -lm

pixelsearch: pixelsearch.c
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ -framework CoreFoundation -framework Security

AppletProfiles.inc: AppletProfiles.plist
	od -An -v -tu1 $< | awk '{ for (i=1; i<=NF; i++) printf "%s,", $$i; print "" }' > $@.tmp
	mv $@.tmp $@

msgeq7: msgeq7.m spectrum.h terminal.h msgeq7-Info.plist
	$(OBJC) $(CPPFLAGS) -D_DARWIN_C_SOURCE $(OBJCFLAGS) -Wall -Wextra $< -o $@ -framework Foundation -framework AVFoundation -framework CoreAudio -framework AudioToolbox -Wl,-sectcreate,__TEXT,__info_plist,msgeq7-Info.plist
	codesign --force --sign - --identifier com.arno1.msgeq7 $@

toys: sweep moire

sweep: sweep.c terminal.h
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ -lm

moire: moire.c terminal.h
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ -lm
