//! Embeds an Info.plist into the binary, so a `cargo run` build (not
//! wrapped in Safire.app) has the privacy usage strings macOS requires
//! before it will ask for Reminders and Calendar access. The bundle made
//! by `script/bundle.sh` has its own, fuller Info.plist. No bundle
//! identifier here: with one, frameworks (user notifications) take the bare
//! binary for an app bundle and abort.

use std::path::PathBuf;

const PLIST: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>NSRemindersUsageDescription</key><string>Safire keeps the tasks in your notes that have a day in sync with Reminders.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>Safire keeps the tasks in your notes that have a day in sync with Reminders.</string>
  <key>NSCalendarsUsageDescription</key><string>Safire shows each day's events in the planner.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Safire shows each day's events in the planner.</string>
</dict>
</plist>
"#;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let out = PathBuf::from(std::env::var("OUT_DIR").expect("cargo sets OUT_DIR")).join("Info.plist");
    std::fs::write(&out, PLIST).expect("write Info.plist");
    println!("cargo:rustc-link-arg-bins=-Wl,-sectcreate,__TEXT,__info_plist,{}", out.display());
}
