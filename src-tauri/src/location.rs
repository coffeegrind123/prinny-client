//! "Share where I am": letting the app's own UI read the device location.
//!
//! Each desktop webview refuses geolocation by default, and for different
//! reasons:
//!
//! - **WebKitGTK (Linux)** fires `permission-request` for every frame and does
//!   not say which frame asked, so our handler in `lib.rs` used to deny all
//!   geolocation. It now grants a request only inside a short one-shot window
//!   the frontend opens just before it calls `navigator.geolocation`, as it
//!   already does for the microphone (`CaptureIntent`). The window is separate
//!   from the capture one, so arming one never grants the other.
//! - **WKWebView (macOS)** denies every request unless the UI delegate
//!   implements a geolocation-permission method. The public one only exists
//!   from macOS 27, and wry implements neither it nor the older private one. So
//!   `install_macos_geolocation` adds the private method,
//!   `_webView:requestGeolocationPermissionForFrame:decisionHandler:`, to wry's
//!   delegate class at runtime.
//! - **WebView2 (Windows)** shows its own prompt when no permission handler is
//!   set, and none is set here.
//! - **Android** prompts through wry's chrome client, gated by origin in
//!   `MainActivity`, provided the manifest declares the location permissions.

#[cfg(any(test, all(not(mobile), target_os = "linux")))]
use std::sync::Mutex;
#[cfg(any(test, all(not(mobile), target_os = "linux")))]
use std::time::{Duration, Instant};

/// When the frontend last said it is about to ask for the location.
#[cfg(all(not(mobile), target_os = "linux"))]
#[derive(Default)]
pub struct LocationIntent(Mutex<Option<Instant>>);

/// How long one `arm_location_intent` keeps the window open. WebKitGTK raises
/// the permission request as soon as `getCurrentPosition`/`watchPosition` is
/// called, so this only has to cover the IPC round trip.
#[cfg(all(not(mobile), target_os = "linux"))]
const LOCATION_INTENT_WINDOW: Duration = Duration::from_secs(15);

/// Takes the armed instant out of `slot`, and reports whether it was armed
/// within `window` of `now`. One arming grants at most one request: the slot
/// is emptied whether or not the arming was still fresh.
#[cfg(any(test, all(not(mobile), target_os = "linux")))]
fn take_fresh(slot: &Mutex<Option<Instant>>, window: Duration, now: Instant) -> bool {
    slot.lock()
        .ok()
        .and_then(|mut guard| guard.take())
        .is_some_and(|at| now.saturating_duration_since(at) < window)
}

#[cfg(all(not(mobile), target_os = "linux"))]
impl LocationIntent {
    /// Consumes the arming for one geolocation permission request.
    pub fn take(&self) -> bool {
        take_fresh(&self.0, LOCATION_INTENT_WINDOW, Instant::now())
    }
}

/// Opens the one-shot window. Called by the frontend right before it asks
/// `navigator.geolocation` for a position.
#[cfg(all(not(mobile), target_os = "linux"))]
#[tauri::command]
pub fn arm_location_intent(state: tauri::State<'_, LocationIntent>) -> Result<(), String> {
    let mut guard = state.0.lock().map_err(|_| "state poisoned".to_string())?;
    *guard = Some(Instant::now());
    Ok(())
}

/// The other shells gate geolocation themselves (see the module comment). The
/// command exists everywhere so the frontend needs no platform branch.
#[cfg(not(all(not(mobile), target_os = "linux")))]
#[tauri::command]
pub fn arm_location_intent() -> Result<(), String> {
    Ok(())
}

/// Adds the private geolocation-permission method to wry's WKUIDelegate class
/// and re-attaches the delegate so WebKit sees it.
///
/// WebKit checks which methods the delegate implements once, in
/// `setUIDelegate:` (`UIDelegate::setDelegate` caches `respondsToSelector:`).
/// wry has already set its delegate by the time this runs, so adding the method
/// alone changes nothing: the same delegate is set again afterwards. wry keeps
/// its own strong reference to the delegate, so the weak `UIDelegate` property
/// still points at a live object throughout.
///
/// `webview` is the `WKWebView` from `PlatformWebview::inner()`.
#[cfg(target_os = "macos")]
pub fn install_macos_geolocation(webview: *mut std::ffi::c_void) {
    use objc2::runtime::{AnyObject, Bool, Imp, Sel};
    use objc2::{ffi, msg_send, sel};

    if webview.is_null() {
        return;
    }

    let webview = webview.cast::<AnyObject>();

    // SAFETY: `webview` is the live WKWebView wry created, and this runs on
    // the main thread inside `with_webview`. `UIDelegate` returns either nil
    // or wry's delegate object.
    let delegate: *mut AnyObject = unsafe { msg_send![webview, UIDelegate] };
    if delegate.is_null() {
        eprintln!("[prinny] WKWebView has no UI delegate; geolocation stays denied");
        return;
    }

    let selector = sel!(_webView:requestGeolocationPermissionForFrame:decisionHandler:);
    // void return, self, _cmd, WKWebView *, WKFrameInfo *, block.
    let types = c"v@:@@@?";

    // SAFETY: the function's signature matches the encoding above, and it is
    // cast to the untyped `Imp` the runtime stores, as every IMP is.
    let added = unsafe {
        let class = (*delegate).class() as *const _ as *mut objc2::runtime::AnyClass;
        let imp: Imp = std::mem::transmute(
            decide_geolocation
                as unsafe extern "C-unwind" fn(
                    *mut AnyObject,
                    Sel,
                    *mut AnyObject,
                    *mut AnyObject,
                    *const block2::Block<dyn Fn(Bool)>,
                ),
        );
        ffi::class_addMethod(class, selector, imp, types.as_ptr())
    };

    if !added.as_bool() {
        // The class already answers it: a newer wry implemented it, or this
        // ran twice. Either way WebKit is already asking someone.
        eprintln!("[prinny] UI delegate already handles geolocation permission");
    }

    // SAFETY: re-setting the same delegate object; see the doc comment.
    unsafe {
        let _: () = msg_send![webview, setUIDelegate: delegate];
    }
}

/// The added delegate method. Grants geolocation to the main frame, which is
/// always our own page (the window never navigates elsewhere: `on_new_window`
/// hands every other URL to the OS), and refuses it to every iframe: link
/// previews, embeds and widgets. CoreLocation still shows the system prompt the
/// first time, using `NSLocationUsageDescription` from Info.plist.
#[cfg(target_os = "macos")]
unsafe extern "C-unwind" fn decide_geolocation(
    _this: *mut objc2::runtime::AnyObject,
    _cmd: objc2::runtime::Sel,
    _webview: *mut objc2::runtime::AnyObject,
    frame: *mut objc2::runtime::AnyObject,
    decision: *const block2::Block<dyn Fn(objc2::runtime::Bool)>,
) {
    use objc2::msg_send;
    use objc2::runtime::Bool;

    if decision.is_null() {
        return;
    }

    let is_main_frame = if frame.is_null() {
        false
    } else {
        // SAFETY: WebKit passes a live WKFrameInfo.
        let main: Bool = unsafe { msg_send![frame, isMainFrame] };
        main.as_bool()
    };

    if !is_main_frame {
        eprintln!("[prinny] denied a geolocation request from an embedded frame");
    }

    // SAFETY: WebKit passes a live block that expects exactly one BOOL.
    unsafe { (*decision).call((Bool::new(is_main_frame),)) };
}

#[cfg(test)]
mod location_intent_tests {
    use super::take_fresh;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    const WINDOW: Duration = Duration::from_secs(15);

    #[test]
    fn unarmed_is_refused() {
        let slot = Mutex::new(None);
        assert!(!take_fresh(&slot, WINDOW, Instant::now()));
    }

    #[test]
    fn fresh_arming_grants_once() {
        let now = Instant::now();
        let slot = Mutex::new(Some(now));
        assert!(take_fresh(&slot, WINDOW, now + Duration::from_secs(1)));
        assert!(!take_fresh(&slot, WINDOW, now + Duration::from_secs(2)));
    }

    #[test]
    fn stale_arming_is_refused_and_consumed() {
        let now = Instant::now();
        let slot = Mutex::new(Some(now));
        assert!(!take_fresh(&slot, WINDOW, now + WINDOW));
        assert!(slot.lock().unwrap().is_none());
    }

    #[test]
    fn arming_after_now_counts_as_fresh() {
        // An Instant read on another thread can land after `now`; that is
        // still an arming that happened just now, not a stale one.
        let now = Instant::now();
        let slot = Mutex::new(Some(now + Duration::from_millis(5)));
        assert!(take_fresh(&slot, WINDOW, now));
    }
}
