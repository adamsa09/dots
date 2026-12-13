// Prints which of the given window ids are actually open.
//
// Apps often "close" a window by ordering it out and keeping it alive
// (menu-bar apps, Settings windows, Spotify, Calendar). yabai still lists
// such a window, and on an inactive space it looks exactly like a real one:
// macOS 27 reports every window there as not ordered in. The window server
// tag 0x2000 tells them apart. It is set on a window that is open, on the
// active space or an inactive one, and cleared when the app closes it.
//
// usage: open_windows <wid>...   prints one open wid per line

#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define WINDOW_TAG_OPEN 0x2000ULL

extern int SLSMainConnectionID(void);
extern CFTypeRef SLSWindowQueryWindows(int cid, CFArrayRef windows, int count);
extern CFTypeRef SLSWindowQueryResultCopyWindows(CFTypeRef query);
extern bool SLSWindowIteratorAdvance(CFTypeRef iterator);
extern uint32_t SLSWindowIteratorGetWindowID(CFTypeRef iterator);
extern uint64_t SLSWindowIteratorGetTags(CFTypeRef iterator);

int main(int argc, char **argv)
{
    int count = argc - 1;
    if (count <= 0) return 0;

    CFMutableArrayRef wids = CFArrayCreateMutable(NULL, count, &kCFTypeArrayCallBacks);
    for (int i = 0; i < count; ++i) {
        uint32_t wid = (uint32_t) strtoul(argv[i + 1], NULL, 10);
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
        CFArrayAppendValue(wids, number);
        CFRelease(number);
    }

    CFTypeRef query = SLSWindowQueryWindows(SLSMainConnectionID(), wids, count);
    if (!query) return 1;
    CFTypeRef iterator = SLSWindowQueryResultCopyWindows(query);
    if (!iterator) return 1;

    while (SLSWindowIteratorAdvance(iterator)) {
        if (SLSWindowIteratorGetTags(iterator) & WINDOW_TAG_OPEN) {
            printf("%u\n", SLSWindowIteratorGetWindowID(iterator));
        }
    }

    CFRelease(iterator);
    CFRelease(query);
    CFRelease(wids);
    return 0;
}
