//! Safe wrappers around the Stage 3 macOS touch bridge
//! (`src/platform/macos_touch/macos_touch_bridge.h`).
//!
//! The bridge is compiled by `build.rs` as the library `macos_touch` and is
//! linked on macOS only; every entry point is thread-safe on its own.

/// Start (or restart) the contact router and the scroll inertia worker.
pub fn touch_init() {
    unsafe { rd_macos_touch_init() };
}

/// Stop the inertia worker and reset all contact state.
pub fn touch_shutdown() {
    unsafe { rd_macos_touch_shutdown() };
}

/// Feed one smooth-scroll delta in pixels (two-finger pan path).
pub fn touch_scroll(dx: i32, dy: i32) {
    unsafe { rd_macos_touch_scroll(dx, dy) };
}

/// Feed one pinch delta: thousandths of scale change (1000 = 1x).
/// Each accumulated 1000 emits one synthetic Cmd+= / Cmd-= zoom step.
pub fn touch_scale(scale_delta_milli: i32) {
    unsafe { rd_macos_touch_scale(scale_delta_milli) };
}

/// One multi-touch contact sample (0=down, 1=move, 2=up, 3=cancel).
///
/// Returns for a tap-up: 1 when it landed on a text input field,
/// 0 when it landed on non-text UI, -1 when no tap focus change occurred.
pub fn touch_contact(
    contact_id: u32,
    event_type: u32,
    norm_x: f32,
    norm_y: f32,
    pressure: f32,
) -> i32 {
    unsafe {
        rd_macos_touch_contact(contact_id, event_type, norm_x, norm_y, pressure)
    }
}

/// Release a press made on the enigo mouse path without synthesizing a
/// click: the bridge posts the release with click state 0 at the current
/// cursor position. Sent when a second finger turns an in-progress
/// one-finger press into a two-finger gesture.
pub fn touch_release_cancelled() {
    unsafe { rd_macos_touch_release_cancelled() };
}

/// Remote mouse input on the ordinary injection path (enigo): hide the
/// system pointer while it is driving the cursor; the idle timer restores it.
pub fn cursor_note_activity() {
    unsafe { rd_macos_cursor_note_activity() };
}

/// Create (or replace) the CGVirtualDisplay; returns its CGDirectDisplayID,
/// or 0 when unavailable or failed.
pub fn vdisp_create(width: u32, height: u32, fps: u32) -> u32 {
    unsafe { rd_macos_vdisp_create(width, height, fps) }
}

/// Destroy the current CGVirtualDisplay, if any.
pub fn vdisp_destroy() {
    unsafe { rd_macos_vdisp_destroy() };
}

extern "C" {
    fn rd_macos_touch_init();
    fn rd_macos_touch_shutdown();
    fn rd_macos_touch_scroll(dx: i32, dy: i32);
    fn rd_macos_touch_scale(scale_delta_milli: i32);
    fn rd_macos_touch_contact(
        contact_id: u32,
        event_type: u32,
        norm_x: f32,
        norm_y: f32,
        pressure: f32,
    ) -> i32;
    fn rd_macos_touch_release_cancelled();
    fn rd_macos_cursor_note_activity();
    fn rd_macos_vdisp_create(width: u32, height: u32, fps: u32) -> u32;
    fn rd_macos_vdisp_destroy();
}
