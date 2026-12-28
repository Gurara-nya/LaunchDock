#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_OPTIONS(NSUInteger, LDInputSourceMask) {
    LDInputSourceNone = 0,
    LDInputSourceTrackpad = 1 << 0,
    LDInputSourceTouchscreen = 1 << 1,
};

/// Starts monitoring built-in trackpad (MultitouchSupport) and HID multi-touch screens (IOKit).
/// Emits normalized trackpad-equivalent centroid and spread radius for 4-finger trackpad
/// and 4/5-finger touchscreen gestures. Hotplugs HID touchscreens dynamically.
LDInputSourceMask LDStartTouchGestures(
    void (^ _Nonnull callback)(double radius, double x, double y, LDInputSourceMask source),
    void (^ _Nullable availabilityChanged)(LDInputSourceMask availableSources));

/// Legacy entry point retained for hardware check compatibility.
BOOL LDStartPinch(void (^ _Nonnull callback)(double radius, double x, double y));
void LDStopPinch(void);
LDInputSourceMask LDAvailableTouchSources(void);

/// Pure-C test helpers for verifying HID touchscreen descriptor & report decoding in unit tests.
typedef struct {
    int32_t activeCount;
    double radius;
    double x;
    double y;
    double widthMM;
    double heightMM;
    int32_t slotCount;
    int32_t reportID;
    bool valid;
    bool emitted;
} LDTouchDecodeResult;

void * _Nullable LDTouchDecoderCreate(const uint8_t * _Nonnull descriptor, size_t length);
void LDTouchDecoderDestroy(void * _Nullable decoder);
LDTouchDecodeResult LDTouchDecoderFeed(void * _Nonnull decoder, uint32_t reportID, const uint8_t * _Nonnull report, size_t length);

#ifdef __cplusplus
}
#endif
