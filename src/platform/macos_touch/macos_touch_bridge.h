/**
 * @file macos_touch_bridge.h
 * @brief Stage 3 macOS touch bridge: pure C ABI over the ObjC++ implementation.
 *
 * Implemented by macos_touch_bridge.mm (Objective-C++17, -fobjc-arc).
 * Every function is safe to call from any thread; all state is mutex-protected.
 */
#ifndef RUSTDESK_MACOS_TOUCH_BRIDGE_H
#define RUSTDESK_MACOS_TOUCH_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Start (or restart) the contact router and the scroll inertia worker. Idempotent. */
void rd_macos_touch_init(void);

/** Stop the inertia worker and reset all contact state. Idempotent. */
void rd_macos_touch_shutdown(void);

/**
 * Feed one smooth-scroll delta in pixels through the inertia engine
 * (legacy PanUpdate path; the contact router's two-finger pan uses an
 * internal 1:1 passthrough instead).
 * Positive dy scrolls down, positive dx scrolls right.
 */
void rd_macos_touch_scroll(int32_t dx, int32_t dy);

/**
 * Feed one pinch delta: thousandths of scale change (1000 = 1x).
 * Each accumulated 1000 emits one synthetic Cmd+= / Cmd-= zoom step.
 */
void rd_macos_touch_scale(int32_t scale_delta_milli);

/**
 * One multi-touch contact sample.
 *
 * Contact semantics follow OpenDisplay's InputInjector: a down event
 * presses the button immediately at the contact point, moves drag it,
 * the matching up releases it, and a second finger landing cancels the
 * press (released with click state 0) and turns the gesture into a
 * scroll. A quick release reports the text-field focus flag below.
 *
 * @param contact_id Stable contact identifier from the client.
 * @param event_type 0=down, 1=move, 2=up, 3=cancel (release every contact).
 * @param norm_x Normalized [0,1] x inside the active display.
 * @param norm_y Normalized [0,1] y inside the active display.
 * @param pressure Normalized [0,1] contact pressure.
 * @return For a tap-up: 1 when it landed on a text input field,
 * 0 when it landed on non-text UI, -1 when no tap focus change occurred.
 */
int32_t rd_macos_touch_contact(uint32_t contact_id, uint32_t event_type,
                               float norm_x, float norm_y, float pressure);

/**
 * Release a press made on the ordinary (enigo) mouse path without
 * synthesizing a click: posts a left mouse up with click state 0 at the
 * current cursor position. The client sends this when a second finger
 * turns an in-progress one-finger press into a two-finger gesture
 * (OpenDisplay's "cancelled" phase): the button state is released, but
 * AppKit/WebKit do not read the release as a click.
 */
void rd_macos_touch_release_cancelled(void);

/**
 * Remote mouse input on the ordinary injection path: hide the system pointer
 * while it is driving the cursor (restored by the same idle timer as touch).
 */
void rd_macos_cursor_note_activity(void);

/**
 * Create (or replace) the CGVirtualDisplay at width x height @ fps.
 * @return The new CGDirectDisplayID, or 0 when unavailable or failed.
 */
uint32_t rd_macos_vdisp_create(uint32_t width, uint32_t height, uint32_t fps);

/** Destroy the current CGVirtualDisplay, if any. */
void rd_macos_vdisp_destroy(void);

#ifdef __cplusplus
}
#endif

#endif /* RUSTDESK_MACOS_TOUCH_BRIDGE_H */
