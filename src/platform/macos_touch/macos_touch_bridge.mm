/**
 * @file macos_touch_bridge.mm
 * @brief Stage 3 macOS touch bridge.
 *
 * Smooth pixel scrolling with host-side inertia (ported from the
 * ref-canvashost smooth_scroll.mm design), an 8-slot contact router with
 * tap / drag / two-finger gesture classification (ref-y700 TouchNative.h
 * slot discipline + ref-canvashost native_touch_workaround.h classifier),
 * an accessibility text-focus hit test (ref-y700 KbAuto.m), and a
 * runtime-only CGVirtualDisplay wrapper (zero private headers).
 *
 * Objective-C++17, -fobjc-arc, public macOS SDK only.
 */

#import <ApplicationServices/ApplicationServices.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

#include "macos_touch_bridge.h"

extern "C" {
// Private CoreGraphics Services (CGS) SPI, the same pair Deskflow/Synergy's
// macOS backend relies on: the per-connection "SetsCursorInBackground"
// property allows a background (non-frontmost) process to hide/show the
// system pointer; CGDisplayHideCursor is otherwise ignored by WindowServer.
typedef int CGSConnection;
CGSConnection _CGSDefaultConnection(void);
CGError CGSSetConnectionProperty(CGSConnection cid, CGSConnection target,
                                 CFStringRef key, CFTypeRef value);
}

namespace {

// ---------------------------------------------------------------- constants

constexpr double kMinMomentumVelocity = 12.0;  ///< px/s; below this coasting stops.
constexpr double kFrictionPerSecond = 5.5;     ///< Inertia decay rate, 1/s.
constexpr double kPixelsPerLine = 10.0;        ///< Fixed-point fields are line-scaled.
constexpr double kMaxVelocity = 14000.0;       ///< Measured fast-flick ceiling, px/s.
constexpr auto kScrollFrame = std::chrono::milliseconds(8);
constexpr double kVelocityWindowDt = 0.025;    ///< Velocity estimation window, s.
constexpr size_t kMaxVelocitySamples = 4;
constexpr double kMinSampleDt = 0.008;         ///< Bursts below this must not inflate velocity.
constexpr double kNominalFirstSampleDt = 0.016;
constexpr double kMaxGestureGapDt = 0.08;      ///< A wider gap ends the gesture.
constexpr double kFirstSampleWeight = 0.35;
constexpr double kVelocityAlpha = 0.55;
constexpr double kInitialReleaseThresholdMs = 45.0;

constexpr size_t kMaxContacts = 8;
constexpr double kPressMoveThreshold = 8.0;         ///< Points; arms a deferred press.
const double kTapDeadZone = std::hypot(3.0, 3.0);  ///< Points, per the reference dead zone.
constexpr double kTapMaxMs = 300.0;
constexpr double kMagnifySpeedDifference = 160.0;  ///< Pinch speed advantage, pt/s.

// Carbon keycodes for the synthetic zoom steps.
constexpr uint16_t kKeycodeEqual = 18;
constexpr uint16_t kKeycodeMinus = 27;

// ---------------------------------------------------------------- state

struct ContactSlot {
    uint32_t contact_id = 0;
    bool active = false;
    double origin_x = 0.0;  ///< Quartz points at press, for the tap dead zone.
    double origin_y = 0.0;
    double x = 0.0;         ///< Quartz points, current.
    double y = 0.0;
    double norm_x = 0.0;    ///< Normalized [0,1], for the double-tap distance.
    double norm_y = 0.0;
    bool press_armed = false;  ///< Deferred press armed but not yet landed.
    std::chrono::steady_clock::time_point down_time {};
};

struct ScrollSample {
    double dt;  ///< Seconds since the previous packet.
    double dy;
    double dx;
};

std::mutex g_lifecycle_mutex;  ///< Serializes init / shutdown.
std::mutex g_scroll_mutex;     ///< Scroll state; held while posting scroll events.
std::mutex g_touch_mutex;      ///< Contact router state.
std::mutex g_scale_mutex;      ///< Scale accumulator.
std::mutex g_vdisp_mutex;      ///< Virtual display state.

// Scroll state (g_scroll_mutex).
bool g_scroll_in_progress = false;
double g_scroll_velocity_x = 0.0;
double g_scroll_velocity_y = 0.0;
double g_point_carry_x = 0.0;  ///< Sub-pixel remainders carried into the next event.
double g_point_carry_y = 0.0;
std::chrono::steady_clock::time_point g_last_input_time {};
double g_input_cadence_ms = 0.0;
double g_release_threshold_ms = kInitialReleaseThresholdMs;
std::array<ScrollSample, kMaxVelocitySamples> g_samples {};
size_t g_sample_count = 0;

// Contact router state (g_touch_mutex).
ContactSlot g_contacts[kMaxContacts];
bool g_dragging = false;
double g_drag_x = 0.0;
double g_drag_y = 0.0;
bool g_two_finger = false;
uint32_t g_tf_id_a = 0;
uint32_t g_tf_id_b = 0;
double g_tf_prev_ax = 0.0;
double g_tf_prev_ay = 0.0;
double g_tf_prev_bx = 0.0;
double g_tf_prev_by = 0.0;
double g_tf_prev_sep = 0.0;
std::chrono::steady_clock::time_point g_tf_time {};
int g_gesture_mode = 0;  ///< 0 undecided, 1 magnify, 2 pan; locked until all contacts lift.
double g_scale_carry = 0.0;  ///< Fractional scale milli carried between samples.
double g_pan_carry_x = 0.0;  ///< Fractional pan pixels carried between samples.
double g_pan_carry_y = 0.0;

// Previous tap (g_touch_mutex), for double-click detection.
bool g_has_prev_tap = false;
double g_prev_tap_x = 0.0;
double g_prev_tap_y = 0.0;
std::chrono::steady_clock::time_point g_prev_tap_time {};

// Scale accumulator (g_scale_mutex).
double g_scale_milli_carry = 0.0;

// Virtual display state (g_vdisp_mutex).
id g_virtual_display = nil;  ///< Retained CGVirtualDisplay, or nil.
uint32_t g_vdisp_id = 0;

// Lifecycle.
std::atomic<bool> g_touch_initialized {false};
std::atomic<bool> g_scroll_stop {false};
std::thread g_scroll_thread;

// Cursor visibility (g_cursor_mutex). While native touch is driving the
// pointer, the real macOS arrow follows every injected mouse event and sits
// under the user's finger on the Mac side. Hide it on every display while
// touches are active and bring it back a moment after the last touch.
constexpr auto kCursorRestoreDelay = std::chrono::milliseconds(1200);
std::mutex g_cursor_mutex;
bool g_cursor_hidden = false;
std::chrono::steady_clock::time_point g_cursor_restore_at {};
std::vector<CGDirectDisplayID> g_cursor_hidden_displays;

void reset_touch_state();
void start_scroll_thread();
void ensure_touch_initialized();
void cursor_note_activity();
void cursor_tick();
void cursor_show_now();
void cursor_refresh_displays();

// ---------------------------------------------------------------- cursor hide

/**
 * Let this background process hide/show the pointer. Without the property
 * WindowServer only honours CGDisplayHideCursor for the frontmost app, so the
 * cursor kept showing while another app was active on the Mac.
 */
void cursor_set_background_property() {
    const CGSConnection conn = _CGSDefaultConnection();
    if (conn == 0) {
        return;
    }
    CFStringRef key = CFStringCreateWithCString(
        kCFAllocatorDefault, "SetsCursorInBackground",
        kCFStringEncodingMacRoman);
    if (!key) {
        return;
    }
    CGSSetConnectionProperty(conn, conn, key, kCFBooleanTrue);
    CFRelease(key);
}

/**
 * Hide the system pointer on every display it can be on. Caller holds
 * g_cursor_mutex. The hide count is per display, so remember exactly which
 * displays were hidden and show the same set later.
 */
void cursor_hide_locked() {
    if (g_cursor_hidden) {
        return;
    }
    cursor_set_background_property();
    std::vector<CGDirectDisplayID> ids;
    uint32_t count = 0;
    CGDirectDisplayID active[16] = {};
    if (CGGetActiveDisplayList(16, active, &count) != kCGErrorSuccess) {
        count = 0;
    }
    for (uint32_t i = 0; i < count; ++i) {
        if (active[i] != 0) {
            ids.push_back(active[i]);
        }
    }
    if (ids.empty()) {
        ids.push_back(CGMainDisplayID());
    }
    const CGDirectDisplayID vdisp =
        static_cast<CGDirectDisplayID>(g_vdisp_id);
    if (vdisp != 0 && std::find(ids.begin(), ids.end(), vdisp) == ids.end()) {
        ids.push_back(vdisp);
    }
    for (const auto id : ids) {
        CGDisplayHideCursor(id);
    }
    // Deskflow's OSXComputer::hideCursor() re-associates right after hiding
    // ("appears to fix 'mouse randomly not hiding' bug"). Callers skip this
    // path while a controller is in relative-mouse mode, which owns the
    // association state.
    CGAssociateMouseAndMouseCursorPosition(true);
    g_cursor_hidden_displays = std::move(ids);
    g_cursor_hidden = true;
}

void cursor_show_locked() {
    if (!g_cursor_hidden) {
        return;
    }
    cursor_set_background_property();
    for (const auto id : g_cursor_hidden_displays) {
        CGDisplayShowCursor(id);
    }
    g_cursor_hidden_displays.clear();
    g_cursor_hidden = false;
}

/**
 * Hide the cursor now (if not already) and push the restore deadline out.
 * Called for every native-touch packet.
 */
void cursor_note_activity() {
    std::lock_guard<std::mutex> lock(g_cursor_mutex);
    g_cursor_restore_at =
        std::chrono::steady_clock::now() + kCursorRestoreDelay;
    cursor_hide_locked();
}

void cursor_show_now() {
    std::lock_guard<std::mutex> lock(g_cursor_mutex);
    cursor_show_locked();
}

/**
 * The display set changed (virtual display created/destroyed) while the
 * cursor is hidden: move the hide from the old set to the new one.
 */
void cursor_refresh_displays() {
    std::lock_guard<std::mutex> lock(g_cursor_mutex);
    if (!g_cursor_hidden) {
        return;
    }
    cursor_show_locked();
    cursor_hide_locked();
}

/**
 * True while a finger is on the glass or a scroll gesture is still
 * in flight. Lock order here: never hold g_cursor_mutex while taking these.
 */
bool touch_input_active() {
    {
        std::lock_guard<std::mutex> lock(g_scroll_mutex);
        if (g_scroll_in_progress) {
            return true;
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_touch_mutex);
        for (const auto &c : g_contacts) {
            if (c.active) {
                return true;
            }
        }
        if (g_dragging || g_two_finger) {
            return true;
        }
    }
    return false;
}

/**
 * Runs on the scroll worker thread every frame (~8 ms). Restores the cursor
 * once no touch is active and the grace delay has elapsed.
 */
void cursor_tick() {
    {
        std::lock_guard<std::mutex> lock(g_cursor_mutex);
        if (!g_cursor_hidden) {
            return;
        }
    }
    if (touch_input_active()) {
        std::lock_guard<std::mutex> lock(g_cursor_mutex);
        g_cursor_restore_at =
            std::chrono::steady_clock::now() + kCursorRestoreDelay;
        return;
    }
    std::lock_guard<std::mutex> lock(g_cursor_mutex);
    if (g_cursor_hidden &&
        std::chrono::steady_clock::now() >= g_cursor_restore_at) {
        cursor_show_locked();
    }
}

// ---------------------------------------------------------------- scroll

double clampd(double v, double lo, double hi) {
    return std::fmin(hi, std::fmax(lo, v));
}

double update_scroll_velocity(double current_velocity, double delta_pixels,
                              double sample_dt, bool had_scroll) {
    const bool fresh_gesture =
        !had_scroll || sample_dt <= 0.0 || sample_dt > kMaxGestureGapDt;
    if (delta_pixels == 0.0) {
        return fresh_gesture ? 0.0 : current_velocity;
    }
    if (fresh_gesture) {
        return clampd((delta_pixels / kNominalFirstSampleDt) * kFirstSampleWeight,
                      -kMaxVelocity, kMaxVelocity);
    }
    // Immediately cancel opposing momentum when the user reverses direction.
    if ((current_velocity > 0.0 && delta_pixels < 0.0) ||
        (current_velocity < 0.0 && delta_pixels > 0.0)) {
        current_velocity = 0.0;
    }
    const double effective_dt = std::fmax(sample_dt, kMinSampleDt);
    const double instant_velocity = delta_pixels / effective_dt;
    // Scale the blend down for sub-frame bursts so coalesced packets cannot
    // ratchet velocity up to the ceiling in a single millisecond.
    const double burst_scale = std::fmin(1.0, sample_dt / kMinSampleDt);
    const double weight = kVelocityAlpha * burst_scale;
    return clampd(current_velocity * (1.0 - weight) + instant_velocity * weight,
                  -kMaxVelocity, kMaxVelocity);
}

/**
 * Post one synthetic scroll event. Caller holds g_scroll_mutex.
 *
 * The exact motion travels in the fixed-point fields (line-scaled); the
 * whole-pixel part stays in the pixel field for applications that ignore the
 * fixed-point fields, and whatever cannot be reported as a whole pixel is
 * carried into the next event on the same axis.
 */
void post_scroll_event(double delta_y, double delta_x, int scroll_phase,
                       int momentum_phase) {
    auto take = [](double &delta, double &carry) -> int32_t {
        carry += delta;
        const int32_t integral = static_cast<int32_t>(std::trunc(carry));
        carry -= integral;
        return integral;
    };
    const int32_t point_y = take(delta_y, g_point_carry_y);
    const int32_t point_x = take(delta_x, g_point_carry_x);
    CGEventRef event = CGEventCreateScrollWheelEvent2(
        nullptr, kCGScrollEventUnitPixel, 2, point_y, point_x, 0);
    if (!event) {
        return;
    }
    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase,
                                scroll_phase);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventMomentumPhase,
                                momentum_phase);
    CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1,
                               delta_y / kPixelsPerLine);
    CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2,
                               delta_x / kPixelsPerLine);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

/**
 * Host-side fallback for clients that do not generate inertia themselves.
 * Waits for the client packet stream to go quiet, then coasts the remaining
 * velocity with exponential friction decay, one frame at a time.
 */
void scroll_worker_loop() {
    while (!g_scroll_stop.load(std::memory_order_relaxed)) {
        std::this_thread::sleep_for(kScrollFrame);
        cursor_tick();
        double velocity_x = 0.0;
        double velocity_y = 0.0;
        {
            std::lock_guard<std::mutex> lock(g_scroll_mutex);
            if (!g_scroll_in_progress ||
                g_scroll_stop.load(std::memory_order_relaxed)) {
                continue;
            }
            const auto release_threshold =
                std::chrono::duration<double, std::milli>(g_release_threshold_ms);
            if (std::chrono::steady_clock::now() - g_last_input_time <
                release_threshold) {
                continue;
            }
            // The finger lifted (or the stream stalled): hand over to inertia.
            velocity_x = g_scroll_velocity_x;
            velocity_y = g_scroll_velocity_y;
            g_scroll_in_progress = false;
        }
        if (std::abs(velocity_x) < kMinMomentumVelocity &&
            std::abs(velocity_y) < kMinMomentumVelocity) {
            continue;
        }

        bool first_coast_frame = true;
        auto previous = std::chrono::steady_clock::now();
        auto next = previous + kScrollFrame;
        while (!g_scroll_stop.load(std::memory_order_relaxed)) {
            const auto now = std::chrono::steady_clock::now();
            if (now < next) {
                std::this_thread::sleep_until(next);
            }
            const auto sample = std::chrono::steady_clock::now();
            const double elapsed =
                std::chrono::duration<double>(sample - previous).count();
            previous = sample;
            velocity_x *= std::exp(-kFrictionPerSecond * elapsed);
            velocity_y *= std::exp(-kFrictionPerSecond * elapsed);
            const bool done = std::abs(velocity_x) < kMinMomentumVelocity &&
                              std::abs(velocity_y) < kMinMomentumVelocity;
            {
                std::lock_guard<std::mutex> lock(g_scroll_mutex);
                if (g_scroll_in_progress) {
                    // A new gesture took over; it posts its own phases.
                    break;
                }
                post_scroll_event(
                    velocity_y * elapsed, velocity_x * elapsed,
                    done ? kCGScrollPhaseEnded : kCGScrollPhaseChanged,
                    first_coast_frame
                        ? kCGMomentumScrollPhaseBegin
                        : (done ? kCGMomentumScrollPhaseEnd
                                : kCGMomentumScrollPhaseContinue));
                first_coast_frame = false;
            }
            cursor_note_activity();
            if (done) {
                break;
            }
            // Never make up missed frames at once: re-anchor the schedule and
            // skip them, while the elapsed-based decay keeps the distance.
            next = std::chrono::steady_clock::now() + kScrollFrame;
        }
    }
}

void rd_macos_touch_scroll_impl(int32_t dx, int32_t dy) {
    const double delta_x = static_cast<double>(dx);
    const double delta_y = static_cast<double>(dy);
    if (delta_x == 0.0 && delta_y == 0.0) {
        return;
    }
    const auto now = std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> lock(g_scroll_mutex);
    const bool had_scroll = g_scroll_in_progress;
    const bool has_previous =
        g_last_input_time.time_since_epoch().count() != 0;
    const double sample_dt = has_previous
        ? std::chrono::duration<double>(now - g_last_input_time).count()
        : 0.0;
    // Learn the client packet period; gaps wider than 100 ms are the end of a
    // gesture and are left out, so idle time cannot stretch the threshold.
    if (sample_dt > 0.001 && sample_dt < 0.1) {
        const double sample_ms = sample_dt * 1000.0;
        g_input_cadence_ms = g_input_cadence_ms == 0.0
            ? sample_ms
            : g_input_cadence_ms * 0.75 + sample_ms * 0.25;
        g_release_threshold_ms = clampd(g_input_cadence_ms * 2.2, 32.0, 100.0);
    }
    // A new gesture starts a fresh window; a mid-stream gap keeps it.
    const bool fresh =
        !had_scroll || sample_dt <= 0.0 || sample_dt > kMaxGestureGapDt;
    if (fresh) {
        g_sample_count = 0;
    }
    if (g_sample_count < kMaxVelocitySamples) {
        g_samples[g_sample_count++] = {sample_dt, delta_y, delta_x};
    } else {
        for (size_t i = 1; i < kMaxVelocitySamples; ++i) {
            g_samples[i - 1] = g_samples[i];
        }
        g_samples[kMaxVelocitySamples - 1] = {sample_dt, delta_y, delta_x};
    }
    // Trim the sample window down to the estimation span.
    double window_dt = 0.0;
    while (g_sample_count > 0 &&
           (g_sample_count > kMaxVelocitySamples ||
            window_dt + g_samples[0].dt > kVelocityWindowDt)) {
        window_dt += g_samples[0].dt;
        for (size_t i = 1; i < g_sample_count; ++i) {
            g_samples[i - 1] = g_samples[i];
        }
        --g_sample_count;
    }
    double window_dy = 0.0;
    double window_dx = 0.0;
    double window_total_dt = 0.0;
    for (size_t i = 0; i < g_sample_count; ++i) {
        window_dy += g_samples[i].dy;
        window_dx += g_samples[i].dx;
        window_total_dt += g_samples[i].dt;
    }
    const double window_velocity_y =
        window_total_dt > 0.0 ? window_dy / window_total_dt : 0.0;
    const double window_velocity_x =
        window_total_dt > 0.0 ? window_dx / window_total_dt : 0.0;
    g_scroll_velocity_y = update_scroll_velocity(
        g_scroll_velocity_y, window_velocity_y * sample_dt, sample_dt,
        had_scroll);
    g_scroll_velocity_x = update_scroll_velocity(
        g_scroll_velocity_x, window_velocity_x * sample_dt, sample_dt,
        had_scroll);
    g_scroll_in_progress = true;
    g_last_input_time = now;
    post_scroll_event(delta_y, delta_x,
                      fresh ? kCGScrollPhaseBegan : kCGScrollPhaseChanged, 0);
}

/**
 * MirrorTouch-style passthrough scroll for the contact router's two-finger
 * pan: post this packet's wheel event immediately at 1:1, with no velocity
 * estimation and no coasting after the fingers lift. The friction engine
 * above stays for the legacy rd_macos_touch_scroll ABI; velocities are
 * deliberately left at zero here so the worker never coasts.
 */
void rd_macos_touch_scroll_direct(int32_t dx, int32_t dy) {
    const double delta_x = static_cast<double>(dx);
    const double delta_y = static_cast<double>(dy);
    if (delta_x == 0.0 && delta_y == 0.0) {
        return;
    }
    std::lock_guard<std::mutex> lock(g_scroll_mutex);
    const bool fresh = !g_scroll_in_progress;
    g_scroll_in_progress = true;
    g_last_input_time = std::chrono::steady_clock::now();
    post_scroll_event(delta_y, delta_x,
                      fresh ? kCGScrollPhaseBegan : kCGScrollPhaseChanged, 0);
}

// ---------------------------------------------------------------- scale

void post_cmd_zoom(bool zoom_in) {
    const uint16_t keycode = zoom_in ? kKeycodeEqual : kKeycodeMinus;
    CGEventRef down = CGEventCreateKeyboardEvent(nullptr, keycode, true);
    CGEventRef up = CGEventCreateKeyboardEvent(nullptr, keycode, false);
    if (down) {
        CGEventSetFlags(down, kCGEventFlagMaskCommand);
        CGEventPost(kCGHIDEventTap, down);
    }
    if (up) {
        CGEventSetFlags(up, kCGEventFlagMaskCommand);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) {
        CFRelease(down);
    }
    if (up) {
        CFRelease(up);
    }
}

void rd_macos_touch_scale_impl(int32_t scale_delta_milli) {
    std::lock_guard<std::mutex> lock(g_scale_mutex);
    g_scale_milli_carry += scale_delta_milli;
    while (g_scale_milli_carry >= 1000.0) {
        g_scale_milli_carry -= 1000.0;
        post_cmd_zoom(true);
    }
    while (g_scale_milli_carry <= -1000.0) {
        g_scale_milli_carry += 1000.0;
        post_cmd_zoom(false);
    }
}

// ---------------------------------------------------------------- mouse + AX

void post_mouse_event(CGEventType type, double x, double y,
                      int64_t click_state) {
    // A real event source plus an explicit click state on every event,
    // ported from OpenDisplay's InputInjector: menu tracking treats
    // sourceless/zero-click synthetic clicks as malformed (the menu
    // opens but its tracking session breaks, leaving zombie menu
    // windows), and an up without an honest click count makes
    // AppKit/WebKit synthesize a click. click_state 0 is reserved for
    // cancelled presses (a second finger turned the gesture into a
    // scroll). Callers hold g_touch_mutex, so the lazy source init is
    // race-free.
    static CGEventSourceRef source = nullptr;
    if (!source) {
        source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    }
    CGEventRef event = CGEventCreateMouseEvent(source, type,
                                               CGPointMake(x, y),
                                               kCGMouseButtonLeft);
    if (!event) {
        return;
    }
    CGEventSetIntegerValueField(event, kCGMouseEventClickState,
                                click_state);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

// Release a press made on the enigo mouse path without synthesizing a
// click. The contact router never saw this press (enigo posted it), so
// there is no contact slot to release: post the mouse up at the current
// cursor position with click state 0 — the button goes up, but
// AppKit/WebKit do not read the release as a click (OpenDisplay's
// "cancelled" phase).
void rd_macos_touch_release_cancelled_impl(void) {
    std::lock_guard<std::mutex> lock(g_touch_mutex);
    CGPoint loc = CGPointZero;
    CGEventRef cur = CGEventCreate(nullptr);
    if (cur) {
        loc = CGEventGetLocation(cur);
        CFRelease(cur);
    }
    post_mouse_event(kCGEventLeftMouseUp, loc.x, loc.y, 0);
}

/**
 * True when the element under (x, y) is a text input field. Resolved through
 * the system-wide accessibility element, KbAuto-style: the role of the hit
 * element decides, not the focus state (which may still be settling).
 */
bool tap_landed_on_text_field(double x, double y) {
    AXUIElementRef system = AXUIElementCreateSystemWide();
    if (!system) {
        return false;
    }
    bool text_field = false;
    AXUIElementRef element = nullptr;
    if (AXUIElementCopyElementAtPosition(system, static_cast<float>(x),
                                         static_cast<float>(y),
                                         &element) == kAXErrorSuccess &&
        element) {
        CFTypeRef role = nullptr;
        if (AXUIElementCopyAttributeValue(element, kAXRoleAttribute, &role) ==
                kAXErrorSuccess &&
            role && CFGetTypeID(role) == CFStringGetTypeID()) {
            NSString *role_string = (__bridge NSString *) role;
            text_field = [role_string isEqualToString:@"AXTextField"] ||
                         [role_string isEqualToString:@"AXTextArea"] ||
                         [role_string isEqualToString:@"AXSearchField"] ||
                         [role_string isEqualToString:@"AXComboBox"];
        }
        if (role) {
            CFRelease(role);
        }
        CFRelease(element);
    }
    CFRelease(system);
    return text_field;
}

// The display contacts are normalized against: the virtual display when one
// is active, else the main display. g_vdisp_id is written under
// g_vdisp_mutex; a torn read of one uint32 is harmless here.
CGRect active_display_bounds() {
    uint32_t display_id = g_vdisp_id;
    if (display_id == 0) {
        display_id = CGMainDisplayID();
    }
    return CGDisplayBounds(static_cast<CGDirectDisplayID>(display_id));
}

// ---------------------------------------------------------------- contacts

int32_t rd_macos_touch_contact_impl(uint32_t contact_id, uint32_t event_type,
                                    float norm_x_f, float norm_y_f,
                                    float pressure) {
    (void) pressure;
    const double norm_x = static_cast<double>(norm_x_f);
    const double norm_y = static_cast<double>(norm_y_f);
    const CGRect bounds = active_display_bounds();
    const double width = bounds.size.width;
    const double height = bounds.size.height;
    const double x = bounds.origin.x + norm_x * width;
    const double y = bounds.origin.y + norm_y * height;
    const auto now = std::chrono::steady_clock::now();

    std::lock_guard<std::mutex> lock(g_touch_mutex);

    auto count_active = []() {
        size_t n = 0;
        for (const auto &c : g_contacts) {
            if (c.active) {
                ++n;
            }
        }
        return n;
    };
    auto find_slot = [&](uint32_t id) -> ContactSlot * {
        for (auto &c : g_contacts) {
            if (c.active && c.contact_id == id) {
                return &c;
            }
        }
        return nullptr;
    };

    // ---- cancel: release everything, so contacts never stick ----
    if (event_type == 3) {
        if (g_dragging) {
            post_mouse_event(kCGEventLeftMouseUp, g_drag_x, g_drag_y, 0);
            g_dragging = false;
        }
        for (auto &c : g_contacts) {
            c = ContactSlot {};
        }
        g_two_finger = false;
        g_gesture_mode = 0;
        g_tf_id_a = 0;
        g_tf_id_b = 0;
        return -1;
    }

    ContactSlot *slot = find_slot(contact_id);
    if (!slot && event_type == 0) {
        for (auto &c : g_contacts) {
            if (!c.active) {
                slot = &c;
                break;
            }
        }
    }
    if (!slot) {
        // up / move for an unknown contact: ignore.
        return -1;
    }

    if (event_type == 0) {
        // ---- down ----
        const size_t active_before = count_active();
        *slot = ContactSlot {};
        slot->contact_id = contact_id;
        slot->active = true;
        slot->origin_x = slot->x = x;
        slot->origin_y = slot->y = y;
        slot->norm_x = norm_x;
        slot->norm_y = norm_y;
        slot->down_time = now;
        if (active_before >= 1) {
            // A second finger landing cancels the in-progress press.
            if (g_dragging) {
                post_mouse_event(kCGEventLeftMouseUp, g_drag_x, g_drag_y, 0);
                g_dragging = false;
            }
            ContactSlot *a = nullptr;
            ContactSlot *b = nullptr;
            for (auto &c : g_contacts) {
                if (!c.active) {
                    continue;
                }
                if (!a) {
                    a = &c;
                } else if (!b) {
                    b = &c;
                }
            }
            if (a && b) {
                g_two_finger = true;
                g_gesture_mode = 0;
                g_tf_id_a = a->contact_id;
                g_tf_id_b = b->contact_id;
                g_tf_prev_ax = a->x;
                g_tf_prev_ay = a->y;
                g_tf_prev_bx = b->x;
                g_tf_prev_by = b->y;
                g_tf_prev_sep = std::hypot(a->x - b->x, a->y - b->y);
                g_tf_time = now;
                // Keep the system cursor under the pair: the two-finger
                // gesture never presses anymore, and coordinate-less
                // scroll events hit whatever is under the cursor.
                CGWarpMouseCursorPosition(
                    CGPointMake((a->x + b->x) / 2.0,
                                (a->y + b->y) / 2.0));
            }
        } else {
            // Deferred press: the contact arms the press but does not land
            // it yet. A second finger landing within the window then cancels
            // with no down/up pair at all -- a landed press plus the cancel
            // up(0) read as a click in Chromium, so every two-finger
            // gesture used to click the page under the first finger. A
            // single finger lands the press on its first committed move;
            // a tap synthesizes the click pair at release.
            slot->press_armed = true;
        }
        return -1;
    }

    if (event_type == 1) {
        // ---- move ----
        slot->x = x;
        slot->y = y;
        slot->norm_x = norm_x;
        slot->norm_y = norm_y;

        if (g_two_finger) {
            ContactSlot *a = find_slot(g_tf_id_a);
            ContactSlot *b = find_slot(g_tf_id_b);
            if (!a || !b) {
                g_two_finger = false;
                g_gesture_mode = 0;
                return -1;
            }
            // Keep the cursor under the pair before any scroll packet.
            CGWarpMouseCursorPosition(
                CGPointMake((a->x + b->x) / 2.0,
                            (a->y + b->y) / 2.0));
            // Average centroid displacement and separation change of the pair.
            const double dx =
                ((a->x - g_tf_prev_ax) + (b->x - g_tf_prev_bx)) / 2.0;
            const double dy =
                ((a->y - g_tf_prev_ay) + (b->y - g_tf_prev_by)) / 2.0;
            const double separation =
                std::hypot(a->x - b->x, a->y - b->y) - g_tf_prev_sep;
            const double sample_seconds = std::chrono::duration<double>(
                                              now - g_tf_time)
                                              .count();
            g_tf_time = now;
            const double previous_sep = g_tf_prev_sep;
            g_tf_prev_ax = a->x;
            g_tf_prev_ay = a->y;
            g_tf_prev_bx = b->x;
            g_tf_prev_by = b->y;
            g_tf_prev_sep = std::hypot(a->x - b->x, a->y - b->y);

            if (g_gesture_mode == 0) {
                if (dx == 0.0 && dy == 0.0 && separation == 0.0) {
                    return -1;
                }
                // Lock the mode once the motion is committed: a pinch must
                // win by a clear speed advantage, else it is a pan.
                if (std::abs(separation) - std::hypot(dx, dy) >=
                    kMagnifySpeedDifference *
                        std::fmax(sample_seconds, kMinSampleDt)) {
                    g_gesture_mode = 1;
                } else {
                    g_gesture_mode = 2;
                }
            }
            if (g_gesture_mode == 1) {
                // Pinch: carry the fractional scale milli between samples.
                if (previous_sep > 1.0) {
                    g_scale_carry += (separation / previous_sep) * 1000.0;
                    const int32_t whole =
                        static_cast<int32_t>(std::trunc(g_scale_carry));
                    if (whole != 0) {
                        g_scale_carry -= whole;
                        rd_macos_touch_scale_impl(whole);
                    }
                }
            } else {
                // Pan: carry fractional pixels between samples, so slow
                // two-finger motion below one pixel per packet still scrolls.
                g_pan_carry_x += dx;
                g_pan_carry_y += dy;
                const int32_t whole_x =
                    static_cast<int32_t>(std::trunc(g_pan_carry_x));
                const int32_t whole_y =
                    static_cast<int32_t>(std::trunc(g_pan_carry_y));
                if (whole_x != 0 || whole_y != 0) {
                    g_pan_carry_x -= whole_x;
                    g_pan_carry_y -= whole_y;
                    rd_macos_touch_scroll_direct(whole_x, whole_y);
                }
            }
            return -1;
        }

        if (count_active() == 1 && g_dragging) {
            // ---- one-finger drag ----
            // The press already landed on contact; every move is a drag.
            // A real touchscreen has no drag threshold, and neither do we:
            // micro-jitter drags are exactly what the finger expects.
            post_mouse_event(kCGEventLeftMouseDragged, slot->x, slot->y, 0);
            g_drag_x = slot->x;
            g_drag_y = slot->y;
        } else if (count_active() == 1 && slot->press_armed) {
            // ---- deferred press ----
            // The press lands on the first committed move; below the
            // threshold the finger is still a candidate two-finger partner.
            const double moved =
                std::hypot(slot->x - slot->origin_x,
                           slot->y - slot->origin_y);
            if (moved >= kPressMoveThreshold) {
                post_mouse_event(kCGEventLeftMouseDown, slot->x, slot->y, 1);
                slot->press_armed = false;
                g_dragging = true;
                g_drag_x = slot->x;
                g_drag_y = slot->y;
            }
        }
        return -1;
    }

    if (event_type != 2) {
        return -1;
    }

    // ---- up ----
    const bool was_dragging = g_dragging;
    const bool last_contact = count_active() == 1;
    const double held_ms =
        std::chrono::duration<double, std::milli>(now - slot->down_time)
            .count();
    const double moved_pt =
        std::hypot(slot->x - slot->origin_x, slot->y - slot->origin_y);
    const double tap_x = slot->x;
    const double tap_y = slot->y;
    const double tap_norm_x = slot->norm_x;
    const double tap_norm_y = slot->norm_y;
    const bool was_armed = slot->press_armed;
    *slot = ContactSlot {};

    if (was_dragging) {
        // The release pairs with the press that landed on contact
        // (clickState 1), matching OpenDisplay's InputInjector; only a
        // *cancelled* press (second finger landed, or a full reset) had
        // already released with 0.
        post_mouse_event(kCGEventLeftMouseUp, tap_x, tap_y, 1);
        g_dragging = false;
    }
    if (g_two_finger) {
        // Leaving a two-finger sequence; the mode lock resets with it.
        g_two_finger = false;
        g_gesture_mode = 0;
        g_tf_id_a = 0;
        g_tf_id_b = 0;
        return -1;
    }
    if (!last_contact || moved_pt > kTapDeadZone || held_ms >= kTapMaxMs) {
        return -1;
    }

    // ---- tap-like release ----
    // With the deferred press a tap never landed a press; synthesize the
    // click pair here so taps keep clicking, and the system counts double
    // clicks from the real-time down/up pairs (no synthetic clickState 2
    // any more). The soft-keyboard flag still reports whether the tap
    // landed on a text field.
    if (was_armed) {
        post_mouse_event(kCGEventLeftMouseDown, tap_x, tap_y, 1);
        post_mouse_event(kCGEventLeftMouseUp, tap_x, tap_y, 1);
    }
    g_has_prev_tap = true;
    g_prev_tap_x = tap_norm_x;
    g_prev_tap_y = tap_norm_y;
    g_prev_tap_time = now;
    return tap_landed_on_text_field(tap_x, tap_y) ? 1 : 0;
}

// ---------------------------------------------------------------- lifecycle

void reset_touch_state() {
    {
        std::lock_guard<std::mutex> lock(g_scroll_mutex);
        g_scroll_in_progress = false;
        g_scroll_velocity_x = 0.0;
        g_scroll_velocity_y = 0.0;
        g_point_carry_x = 0.0;
        g_point_carry_y = 0.0;
        g_last_input_time = {};
        g_input_cadence_ms = 0.0;
        g_release_threshold_ms = kInitialReleaseThresholdMs;
        g_sample_count = 0;
    }
    {
        std::lock_guard<std::mutex> lock(g_touch_mutex);
        for (auto &c : g_contacts) {
            c = ContactSlot {};
        }
        g_dragging = false;
        g_drag_x = 0.0;
        g_drag_y = 0.0;
        g_two_finger = false;
        g_gesture_mode = 0;
        g_tf_id_a = 0;
        g_tf_id_b = 0;
        g_scale_carry = 0.0;
        g_pan_carry_x = 0.0;
        g_pan_carry_y = 0.0;
        g_has_prev_tap = false;
        g_prev_tap_x = 0.0;
        g_prev_tap_y = 0.0;
        g_tf_time = {};
        g_prev_tap_time = {};
    }
    {
        std::lock_guard<std::mutex> lock(g_scale_mutex);
        g_scale_milli_carry = 0.0;
    }
}

void start_scroll_thread() {
    g_scroll_stop.store(false, std::memory_order_relaxed);
    g_scroll_thread = std::thread(scroll_worker_loop);
}

void ensure_touch_initialized() {
    if (g_touch_initialized.load(std::memory_order_acquire)) {
        return;
    }
    std::lock_guard<std::mutex> lock(g_lifecycle_mutex);
    if (g_touch_initialized.load(std::memory_order_relaxed)) {
        return;
    }
    reset_touch_state();
    start_scroll_thread();
    g_touch_initialized.store(true, std::memory_order_release);
}

// ---------------------------------------------------------------- virtual display

/**
 * KVC with a respondsToSelector guard: the private CGVirtualDisplay classes
 * differ across macOS versions, and a missing key must not throw.
 */
void kvc_set(id object, NSString *key, id value) {
    if (!object) {
        return;
    }
    NSString *first = [key substringToIndex:1];
    NSString *setter = [@"set" stringByAppendingString:[first capitalizedString]];
    setter = [setter stringByAppendingString:[key substringFromIndex:1]];
    if (![object respondsToSelector:NSSelectorFromString(setter)]) {
        return;
    }
    @autoreleasepool {
        [object setValue:value forKey:key];
    }
}

id objc_call0(id receiver, const char *selector) {
    return ((id (*)(id, SEL)) objc_msgSend)(receiver,
                                            sel_registerName(selector));
}

}  // namespace

// ---------------------------------------------------------------- C ABI

void rd_macos_touch_init(void) {
    std::lock_guard<std::mutex> lock(g_lifecycle_mutex);
    cursor_show_now();
    if (g_scroll_thread.joinable()) {
        g_scroll_stop.store(true, std::memory_order_relaxed);
        g_scroll_thread.join();
    }
    reset_touch_state();
    start_scroll_thread();
    g_touch_initialized.store(true, std::memory_order_release);
}

void rd_macos_touch_shutdown(void) {
    std::lock_guard<std::mutex> lock(g_lifecycle_mutex);
    if (!g_touch_initialized.load(std::memory_order_acquire)) {
        return;
    }
    g_scroll_stop.store(true, std::memory_order_relaxed);
    if (g_scroll_thread.joinable()) {
        g_scroll_thread.join();
    }
    reset_touch_state();
    cursor_show_now();
    g_touch_initialized.store(false, std::memory_order_release);
}

void rd_macos_touch_scroll(int32_t dx, int32_t dy) {
    ensure_touch_initialized();
    cursor_note_activity();
    rd_macos_touch_scroll_impl(dx, dy);
}

void rd_macos_touch_scale(int32_t scale_delta_milli) {
    ensure_touch_initialized();
    cursor_note_activity();
    rd_macos_touch_scale_impl(scale_delta_milli);
}

int32_t rd_macos_touch_contact(uint32_t contact_id, uint32_t event_type,
                               float norm_x, float norm_y, float pressure) {
    ensure_touch_initialized();
    cursor_note_activity();
    return rd_macos_touch_contact_impl(contact_id, event_type, norm_x, norm_y,
                                       pressure);
}

/**
 * Remote mouse input on the ordinary injection path (enigo): hide the system
 * pointer while it is driving the cursor. The same idle timer restores it.
 */
void rd_macos_cursor_note_activity(void) {
    ensure_touch_initialized();
    cursor_note_activity();
}

/**
 * Release a press made on the ordinary (enigo) mouse path without
 * synthesizing a click (click state 0), at the current cursor position.
 */
void rd_macos_touch_release_cancelled(void) {
    ensure_touch_initialized();
    cursor_note_activity();
    rd_macos_touch_release_cancelled_impl();
}

uint32_t rd_macos_vdisp_create(uint32_t width, uint32_t height, uint32_t fps) {
    std::lock_guard<std::mutex> lock(g_vdisp_mutex);
    // Replace any existing display.
    g_virtual_display = nil;
    g_vdisp_id = 0;

    Class descriptor_class = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class display_class = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptor_class || !display_class) {
        NSLog(@"[rustdesk] CGVirtualDisplay unavailable on this macOS version");
        return 0;
    }

    id descriptor_alloc = objc_call0(descriptor_class, "alloc");
    id descriptor =
        descriptor_alloc ? objc_call0(descriptor_alloc, "init") : nil;
    if (!descriptor) {
        return 0;
    }
    kvc_set(descriptor, @"name", @"RustDesk Virtual Display");
    kvc_set(descriptor, @"maxPixelsWide", @(width));
    kvc_set(descriptor, @"maxPixelsHigh", @(height));
    // Nominal ~127 dpi panel size, so macOS does not synthesize oversized modes.
    kvc_set(descriptor, @"sizeInMillimeters",
           [NSValue valueWithSize:NSMakeSize(width / 5.0, height / 5.0)]);
    kvc_set(descriptor, @"vendorID", @(0x5244));  // "RD"
    kvc_set(descriptor, @"productID", @(1));
    kvc_set(descriptor, @"serialNum", @(1));
    if ([descriptor
            respondsToSelector:NSSelectorFromString(@"setDispatchQueue:")]) {
        ((void (*)(id, SEL, dispatch_queue_t)) objc_msgSend)(
            descriptor, sel_registerName("setDispatchQueue:"),
            dispatch_get_main_queue());
    }

    id display_alloc = objc_call0(display_class, "alloc");
    if (!display_alloc ||
        ![display_class instancesRespondToSelector:@selector(initWithDescriptor:)]) {
        NSLog(@"[rustdesk] CGVirtualDisplay has no initWithDescriptor:");
        return 0;
    }
    id display = ((id (*)(id, SEL, id)) objc_msgSend)(
        display_alloc, @selector(initWithDescriptor:), descriptor);
    if (!display) {
        NSLog(@"[rustdesk] CGVirtualDisplay initWithDescriptor: failed");
        return 0;
    }

    // Pin the mode list to exactly the requested resolution.
    Class settings_class = NSClassFromString(@"CGVirtualDisplaySettings");
    Class mode_class = NSClassFromString(@"CGVirtualDisplayMode");
    if (settings_class && mode_class) {
        const NSUInteger refresh = fps ? fps : 60;
        id settings_alloc = objc_call0(settings_class, "alloc");
        id settings = settings_alloc ? objc_call0(settings_alloc, "init") : nil;
        if ([mode_class instancesRespondToSelector:
                                 @selector(initWithWidth:height:refreshRate:)]) {
            id mode_alloc = objc_call0(mode_class, "alloc");
            id mode = mode_alloc
                ? ((id (*)(id, SEL, NSUInteger, NSUInteger, CGFloat))
                      objc_msgSend)(mode_alloc,
                                    @selector(initWithWidth:height:refreshRate:),
                                    (NSUInteger) width, (NSUInteger) height,
                                    (CGFloat) refresh)
                : nil;
            if (settings && mode) {
                kvc_set(settings, @"modes", @[mode]);
                kvc_set(settings, @"hiDPI", @(0));
                if ([display respondsToSelector:@selector(applySettings:)]) {
                    ((BOOL (*)(id, SEL, id)) objc_msgSend)(
                        display, @selector(applySettings:), settings);
                }
            }
        }
    }

    g_virtual_display = display;
    if ([display respondsToSelector:NSSelectorFromString(@"displayID")]) {
        NSNumber *display_id = [display valueForKey:@"displayID"];
        g_vdisp_id = display_id ? display_id.unsignedIntValue : 0;
    }
    NSLog(@"[rustdesk] virtual display created: id=%u %ux%u@%u", g_vdisp_id,
          width, height, fps);
    cursor_refresh_displays();
    return g_vdisp_id;
}

void rd_macos_vdisp_destroy(void) {
    std::lock_guard<std::mutex> lock(g_vdisp_mutex);
    if (g_virtual_display) {
        NSLog(@"[rustdesk] destroying virtual display %u", g_vdisp_id);
        g_virtual_display = nil;  // ARC releases; WindowServer reconfigures.
        g_vdisp_id = 0;
    }
    cursor_refresh_displays();
}
