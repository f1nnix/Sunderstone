//! Small AppKit bridges for standard macOS behaviour GPUI does not expose.

use std::process::{Child, Command, Stdio};
use std::sync::Mutex;

/// Register the "Help" menu with AppKit so it gets the system search field
/// (searching every menu item) and the help book behaviour.
pub fn register_help_menu() {
    #[cfg(target_os = "macos")]
    {
        use objc2::MainThreadMarker;
        use objc2_app_kit::NSApplication;
        use objc2_foundation::NSString;
        let Some(mtm) = MainThreadMarker::new() else { return };
        let app = NSApplication::sharedApplication(mtm);
        let Some(main) = app.mainMenu() else { return };
        let title = NSString::from_str("Help");
        if let Some(item) = main.itemWithTitle(&title)
            && let Some(menu) = item.submenu()
        {
            app.setHelpMenu(Some(&menu));
        }
    }
}

/// The standard About panel (name, version and icon come from Info.plist).
pub fn show_about_panel() {
    #[cfg(target_os = "macos")]
    {
        use objc2::MainThreadMarker;
        use objc2_app_kit::NSApplication;
        let Some(mtm) = MainThreadMarker::new() else { return };
        let app = NSApplication::sharedApplication(mtm);
        app.orderFrontStandardAboutPanel(None);
        app.activate();
    }
}

static SPEECH: Mutex<Option<Child>> = Mutex::new(None);

/// Edit ▸ Speech ▸ Start Speaking.
pub fn start_speaking(text: &str) {
    stop_speaking();
    let text = text.trim();
    if text.is_empty() {
        return;
    }
    let child = Command::new("/usr/bin/say")
        .arg("--")
        .arg(text)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    if let (Ok(child), Ok(mut slot)) = (child, SPEECH.lock()) {
        *slot = Some(child);
    }
}

/// Edit ▸ Speech ▸ Stop Speaking.
pub fn stop_speaking() {
    if let Ok(mut slot) = SPEECH.lock()
        && let Some(mut child) = slot.take()
    {
        let _ = child.kill();
        let _ = child.wait();
    }
}

/// The README shipped inside the app bundle, or the one in the source tree.
pub fn help_file() -> Option<std::path::PathBuf> {
    let bundled = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|p| p.join("../Resources/README.md")))
        .filter(|p| p.is_file());
    bundled.or_else(|| {
        let dev = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("README.md");
        dev.is_file().then_some(dev)
    })
}
