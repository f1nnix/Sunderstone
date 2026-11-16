//! Bridge to Apple's EventKit: Reminders (read/write) and Calendar events (read-only).
//!
//! # Threading model
//!
//! EventKit objects are not thread-safe, so exactly one `EKEventStore` exists, created and used
//! only on a dedicated `eventkit` thread started by [`EventKit::start`]. The rest of the app holds
//! the cheap, cloneable, `Send + Sync` [`EventKit`] handle: every method sends a job over an
//! `mpsc` channel and blocks the calling thread until the EventKit thread answers. Jobs run one at
//! a time, each inside its own autorelease pool, and only plain Rust data ([`ReminderData`],
//! [`ReminderList`], ...) crosses back, so no Objective-C object ever leaves that thread.
//! Call the blocking methods from a background thread, not from the UI thread.
//!
//! EventKit's asynchronous APIs (reminder fetches, access prompts) are awaited on the EventKit
//! thread through a channel with a timeout, so a callback that never arrives becomes an error (or
//! the current access status) instead of a hang.
//!
//! Every change to the store (made here, in Reminders/Calendar, or by iCloud sync) posts
//! `EKEventStoreChangedNotification`; the `on_change` callback passed to [`EventKit::start`] runs
//! for each one on whatever thread EventKit posts it from (usually the main thread). Keep it
//! cheap and non-blocking, e.g. just schedule a refresh.
//!
//! Dropping the last handle stops the thread and removes the notification observer.
//!
//! Reminder and event operations return `Err` unless the app has *full* access, so a missing
//! permission is never mistaken for "everything was deleted" by the sync.
//!
//! The app bundle's Info.plist needs `NSRemindersFullAccessUsageDescription` and
//! `NSCalendarsFullAccessUsageDescription` (plus `NSRemindersUsageDescription` /
//! `NSCalendarsUsageDescription` for macOS 13); without them macOS terminates the app as soon as
//! access is requested.

use chrono::NaiveDate;

#[cfg(target_os = "macos")]
use std::sync::{Arc, mpsc};

#[cfg(target_os = "macos")]
use objc2_event_kit::EKEntityType;

/// Authorization status for reminders or calendar events.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Access {
    NotDetermined,
    Restricted,
    Denied,
    WriteOnly,
    Full,
}

/// A snapshot of one reminder.
#[derive(Clone, Debug, PartialEq)]
pub struct ReminderData {
    /// `calendarItemIdentifier`: stable on this Mac.
    pub identifier: String,
    /// `calendarItemExternalIdentifier`: the server-side id, shared across devices.
    pub external_id: Option<String>,
    /// `calendarIdentifier` of the list the reminder is in.
    pub list_id: String,
    pub title: String,
    /// Year/month/day of the due date components, as stored (no time zone conversion).
    pub day: Option<NaiveDate>,
    /// Hour/minute of the due date components when the reminder has a time.
    pub time: Option<(u8, u8)>,
    pub completed: bool,
    /// Day of `completionDate` in the local time zone.
    pub completion_day: Option<NaiveDate>,
    /// EventKit priority: 0 none, 1 high, 5 medium, 9 low.
    pub priority: u8,
    pub url: Option<String>,
    /// `lastModifiedDate`, seconds since 1970.
    pub modified: Option<f64>,
}

/// A reminder list (an `EKCalendar` that holds reminders).
#[derive(Clone, Debug, PartialEq)]
pub struct ReminderList {
    pub id: String,
    pub title: String,
    /// Title of the account the list lives in (iCloud, On My Mac, ...).
    pub source: String,
    pub writable: bool,
    /// List colour, sRGB 0..1.
    pub color: Option<[f32; 3]>,
}

/// A calendar event occurrence.
#[derive(Clone, Debug, PartialEq)]
pub struct CalendarEvent {
    pub title: String,
    /// Seconds since 1970.
    pub start: f64,
    /// Seconds since 1970.
    pub end: f64,
    pub all_day: bool,
    /// Calendar colour, sRGB 0..1.
    pub color: [f32; 3],
    /// Calendar title.
    pub calendar: String,
}

/// Fields to write; `None` leaves a field unchanged.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ReminderPatch {
    pub title: Option<String>,
    /// `Some(None)` clears the date.
    pub day: Option<Option<NaiveDate>>,
    pub completed: Option<bool>,
    /// 0..=9; anything larger is rejected.
    pub priority: Option<u8>,
    /// `Some(None)` (or an empty string) clears the URL.
    pub url: Option<Option<String>>,
    /// Move the reminder to the list with this id (`update` only; `create`
    /// takes the list as its own argument).
    pub list: Option<String>,
}

/// How to find a reminder: by identifier first, then external identifier, then URL.
#[derive(Clone, Debug, PartialEq)]
pub struct ReminderKey {
    pub identifier: String,
    pub external_id: Option<String>,
    pub url: Option<String>,
}

/// Handle to the EventKit thread. Cheap to clone; `Send + Sync`.
#[derive(Clone)]
pub struct EventKit {
    #[cfg(target_os = "macos")]
    jobs: mpsc::Sender<mac::Job>,
}

const _: () = {
    fn assert_send_sync<T: Send + Sync>() {}
    let _ = assert_send_sync::<EventKit>;
};

#[cfg(target_os = "macos")]
impl EventKit {
    /// Start the thread that owns the single `EKEventStore`. `on_change` is called (from any
    /// thread) whenever `EKEventStoreChangedNotification` fires for that store.
    pub fn start(on_change: impl Fn() + Send + Sync + 'static) -> EventKit {
        EventKit {
            jobs: mac::spawn(Arc::new(on_change)),
        }
    }

    /// Current Reminders authorization; never prompts.
    pub fn reminders_access() -> Access {
        mac::access(EKEntityType::Reminder)
    }

    /// Current Calendar authorization; never prompts.
    pub fn calendar_access() -> Access {
        mac::access(EKEntityType::Event)
    }

    /// Ask for full Reminders access (shows the system prompt the first time) and return the
    /// resulting status.
    pub fn request_reminders_access(&self) -> Access {
        self.call(|store| store.request_access(EKEntityType::Reminder))
            .unwrap_or_else(Self::reminders_access)
    }

    /// Ask for full Calendar access (shows the system prompt the first time) and return the
    /// resulting status.
    pub fn request_calendar_access(&self) -> Access {
        self.call(|store| store.request_access(EKEntityType::Event))
            .unwrap_or_else(Self::calendar_access)
    }

    /// Every reminder list, writable ones first, in the order Reminders shows them.
    pub fn lists(&self) -> Result<Vec<ReminderList>, String> {
        self.call(|store| store.lists())
            .unwrap_or_else(stopped)
    }

    /// The list with `id` if it still exists. If it was deleted, Reminders' own default list
    /// (no list is made again behind the user's back). Without an `id` (the first sync): a
    /// writable list called `title` if there is one; otherwise create a new reminder list called
    /// `title` in the account of the default reminder list (falling back to any account that
    /// already holds reminder lists), save it, and return it.
    pub fn ensure_list(&self, id: Option<String>, title: String) -> Result<ReminderList, String> {
        self.call(move |store| store.ensure_list(id.as_deref(), &title))
            .unwrap_or_else(stopped)
    }

    /// Whether a reminder list with `id` exists.
    pub fn list_exists(&self, id: String) -> Result<bool, String> {
        self.call(move |store| store.list_exists(&id))
            .unwrap_or_else(stopped)
    }

    /// Look up reminders. Each key is tried by identifier (the reminder is refreshed; a failed
    /// refresh counts as missing), then by external identifier, then by URL, the last two against
    /// one fetch of all reminders that only happens if some key needs it. The result has the same
    /// length and order as `keys`; `None` means not found anywhere.
    pub fn get(&self, keys: Vec<ReminderKey>) -> Result<Vec<Option<ReminderData>>, String> {
        self.call(move |store| store.get(&keys))
            .unwrap_or_else(stopped)
    }

    /// Create a reminder in the list `list_id` with the fields in `patch`.
    pub fn create(&self, list_id: String, patch: ReminderPatch) -> Result<ReminderData, String> {
        self.call(move |store| store.create(&list_id, &patch))
            .unwrap_or_else(stopped)
    }

    /// Fetch the reminder fresh, apply only the fields in the patch and save. `Err` if the
    /// reminder is gone.
    pub fn update(&self, identifier: String, patch: ReminderPatch) -> Result<ReminderData, String> {
        self.call(move |store| store.update(&identifier, &patch))
            .unwrap_or_else(stopped)
    }

    /// Delete a reminder; `Ok(())` also when it is already gone.
    pub fn delete(&self, identifier: String) -> Result<(), String> {
        self.call(move |store| store.delete(&identifier))
            .unwrap_or_else(stopped)
    }

    /// Events overlapping `[from 00:00 local, to+1 00:00 local)` in all calendars, sorted by start.
    pub fn events(&self, from: NaiveDate, to: NaiveDate) -> Result<Vec<CalendarEvent>, String> {
        self.call(move |store| store.events(from, to))
            .unwrap_or_else(stopped)
    }

    /// Delete a reminder list and everything in it; `Ok(())` if it is already gone. Only the
    /// self-test uses this, for the list it made.
    pub fn delete_list(&self, id: String) -> Result<(), String> {
        self.call(move |store| store.delete_list(&id))
            .unwrap_or_else(stopped)
    }

    /// Run `job` on the EventKit thread and wait for its answer; `None` if the thread is gone.
    fn call<T: Send + 'static>(
        &self,
        job: impl FnOnce(&mac::Store) -> T + Send + 'static,
    ) -> Option<T> {
        let (reply, answer) = mpsc::sync_channel(1);
        let job: mac::Job = Box::new(move |store| {
            let _ = reply.send(job(store));
        });
        self.jobs.send(job).ok()?;
        answer.recv().ok()
    }
}

#[cfg(target_os = "macos")]
fn stopped<T>() -> Result<T, String> {
    Err("The EventKit thread is not running".into())
}

/// Stubs for platforms without EventKit; see the macOS implementation for documentation.
#[cfg(not(target_os = "macos"))]
impl EventKit {
    const UNSUPPORTED: &str = "EventKit is only available on macOS";

    pub fn start(_on_change: impl Fn() + Send + Sync + 'static) -> EventKit {
        EventKit {}
    }
    pub fn reminders_access() -> Access {
        Access::Denied
    }
    pub fn calendar_access() -> Access {
        Access::Denied
    }
    pub fn request_reminders_access(&self) -> Access {
        Access::Denied
    }
    pub fn request_calendar_access(&self) -> Access {
        Access::Denied
    }
    pub fn lists(&self) -> Result<Vec<ReminderList>, String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn ensure_list(&self, _id: Option<String>, _title: String) -> Result<ReminderList, String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn list_exists(&self, _id: String) -> Result<bool, String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn get(&self, _keys: Vec<ReminderKey>) -> Result<Vec<Option<ReminderData>>, String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn create(&self, _list_id: String, _patch: ReminderPatch) -> Result<ReminderData, String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn update(
        &self,
        _identifier: String,
        _patch: ReminderPatch,
    ) -> Result<ReminderData, String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn delete(&self, _identifier: String) -> Result<(), String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn delete_list(&self, _id: String) -> Result<(), String> {
        Err(Self::UNSUPPORTED.into())
    }
    pub fn events(&self, _from: NaiveDate, _to: NaiveDate) -> Result<Vec<CalendarEvent>, String> {
        Err(Self::UNSUPPORTED.into())
    }
}

/// Pure conversions, kept apart from the Objective-C calls so they can be unit tested.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod helpers {
    use chrono::{DateTime, Local, NaiveDate, NaiveTime, TimeDelta, TimeZone};

    use super::ReminderPatch;

    /// `NSDateComponentUndefined` (`NSIntegerMax`).
    pub(super) const UNDEFINED: isize = isize::MAX;

    /// A date from date-component values; `None` if any is undefined or out of range.
    pub(super) fn date_from_parts(year: isize, month: isize, day: isize) -> Option<NaiveDate> {
        NaiveDate::from_ymd_opt(
            i32::try_from(year).ok()?,
            u32::try_from(month).ok()?,
            u32::try_from(day).ok()?,
        )
    }

    /// Hour and minute from date-component values; `None` when the hour is undefined (a
    /// date-only due date). An undefined minute counts as 0.
    pub(super) fn time_from_parts(hour: isize, minute: isize) -> Option<(u8, u8)> {
        if hour == UNDEFINED {
            return None;
        }
        let minute = if minute == UNDEFINED { 0 } else { minute };
        let hour = u8::try_from(hour).ok().filter(|hour| *hour < 24)?;
        let minute = u8::try_from(minute).ok().filter(|minute| *minute < 60)?;
        Some((hour, minute))
    }

    /// The local calendar day containing `timestamp` (seconds since 1970).
    pub(super) fn local_day(timestamp: f64) -> Option<NaiveDate> {
        if !timestamp.is_finite() {
            return None;
        }
        let utc = DateTime::from_timestamp(timestamp.floor() as i64, 0)?;
        Some(utc.with_timezone(&Local).date_naive())
    }

    /// Seconds since 1970 of the first local instant of `day` (00:00, or the end of a DST gap
    /// that swallows midnight).
    pub(super) fn local_midnight(day: NaiveDate) -> f64 {
        let midnight = day.and_time(NaiveTime::MIN);
        (0..=2)
            .filter_map(|hours| TimeDelta::try_hours(hours).map(|delta| midnight + delta))
            .find_map(|time| Local.from_local_datetime(&time).earliest())
            .map(|time| time.timestamp() as f64)
            .unwrap_or_else(|| midnight.and_utc().timestamp() as f64)
    }

    /// `day` moved by `days` calendar days.
    pub(super) fn shift_date(day: NaiveDate, days: i64) -> Option<NaiveDate> {
        day.checked_add_signed(TimeDelta::try_days(days)?)
    }

    /// Move `timestamp` by `days` calendar days, keeping its local wall-clock time across DST
    /// changes (falling back to whole 24 h days when that wall-clock time does not exist).
    pub(super) fn shift_days(timestamp: f64, days: i64) -> f64 {
        let fixed = timestamp + days as f64 * 86_400.0;
        if days == 0 || !timestamp.is_finite() {
            return timestamp;
        }
        let seconds = timestamp.floor();
        let Some(utc) = DateTime::from_timestamp(seconds as i64, 0) else {
            return fixed;
        };
        let wall = utc.with_timezone(&Local).naive_local();
        TimeDelta::try_days(days)
            .and_then(|delta| wall.checked_add_signed(delta))
            .and_then(|moved| Local.from_local_datetime(&moved).earliest())
            .map(|moved| moved.timestamp() as f64 + (timestamp - seconds))
            .unwrap_or(fixed)
    }

    /// Whether an event `[start, end)` overlaps the range `[from, to)`; a zero-length event
    /// counts when it starts inside the range.
    pub(super) fn overlaps(start: f64, end: f64, from: f64, to: f64) -> bool {
        start < to && (end > from || start >= from)
    }

    /// Reject patches EventKit would refuse to save, before anything is modified.
    pub(super) fn validate(patch: &ReminderPatch) -> Result<(), String> {
        match patch.priority {
            Some(priority) if priority > 9 => {
                Err(format!("Invalid priority {priority} (expected 0-9)"))
            }
            _ => Ok(()),
        }
    }

    /// Clamp a colour component to 0..1.
    pub(super) fn unit(component: f64) -> f32 {
        if component.is_finite() {
            component.clamp(0.0, 1.0) as f32
        } else {
            0.0
        }
    }
}

#[cfg(target_os = "macos")]
mod mac {
    use std::collections::{HashMap, HashSet};
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::ptr::NonNull;
    use std::sync::{Arc, mpsc};
    use std::time::Duration;

    use block2::RcBlock;
    use chrono::{Datelike, NaiveDate};
    use objc2::rc::{Retained, autoreleasepool};
    use objc2::runtime::{AnyObject, Bool, NSObjectProtocol, ProtocolObject};
    use objc2::{msg_send, sel};
    use objc2_app_kit::{NSColor, NSColorSpace};
    use objc2_event_kit::{
        EKAlarm, EKAuthorizationStatus, EKCalendar, EKCalendarItem, EKEntityMask, EKEntityType,
        EKEvent, EKEventStore, EKEventStoreChangedNotification, EKReminder, EKSource,
    };
    use objc2_foundation::{
        NSArray, NSCalendar, NSCalendarIdentifierGregorian, NSCopying, NSDate,
        NSDateComponentUndefined, NSDateComponents, NSError, NSInteger, NSNotification,
        NSNotificationCenter, NSString, NSTimeZone, NSUInteger, NSURL,
    };

    use super::helpers::{self, UNDEFINED};
    use super::{Access, CalendarEvent, ReminderData, ReminderKey, ReminderList, ReminderPatch};

    const _: () = assert!(UNDEFINED == NSDateComponentUndefined);

    /// How long to wait for EventKit's asynchronous callbacks.
    const CALLBACK_TIMEOUT: Duration = Duration::from_secs(30);
    /// How long to wait for the user to answer an access prompt.
    const PROMPT_TIMEOUT: Duration = Duration::from_secs(300);
    /// Colour for events whose calendar colour cannot be read.
    const GREY: [f32; 3] = [0.6, 0.6, 0.6];

    /// Work sent to the EventKit thread.
    pub(super) type Job = Box<dyn FnOnce(&Store) + Send>;

    /// Spawn the EventKit thread; it runs until every sender is dropped.
    pub(super) fn spawn(on_change: Arc<dyn Fn() + Send + Sync>) -> mpsc::Sender<Job> {
        let (jobs, queue) = mpsc::channel::<Job>();
        // If the thread cannot start, `queue` is dropped with the closure and every call reports
        // that the EventKit thread is not running.
        let _ = std::thread::Builder::new()
            .name("eventkit".into())
            .spawn(move || {
                let store = autoreleasepool(|_| Store::open(on_change));
                for job in queue {
                    autoreleasepool(|_| {
                        // A panicking job drops its reply sender, so its caller gets an error and
                        // the thread keeps serving the others.
                        let _ = catch_unwind(AssertUnwindSafe(|| job(&store)));
                    });
                }
                autoreleasepool(|_| drop(store));
            });
        jobs
    }

    /// Authorization status for `entity`, without prompting.
    pub(super) fn access(entity: EKEntityType) -> Access {
        // SAFETY: class method that only reads the TCC status; callable from any thread.
        let status = unsafe { EKEventStore::authorizationStatusForEntityType(entity) };
        match status {
            EKAuthorizationStatus::NotDetermined => Access::NotDetermined,
            EKAuthorizationStatus::Restricted => Access::Restricted,
            EKAuthorizationStatus::FullAccess => Access::Full,
            EKAuthorizationStatus::WriteOnly => Access::WriteOnly,
            _ => Access::Denied,
        }
    }

    /// `Err` unless the app has full access to `entity`.
    fn require(entity: EKEntityType) -> Result<(), String> {
        if access(entity) == Access::Full {
            Ok(())
        } else if entity == EKEntityType::Reminder {
            Err("Safire does not have full access to Reminders".into())
        } else {
            Err("Safire does not have full access to Calendars".into())
        }
    }

    /// The event store plus its change observer. Lives on the EventKit thread only.
    pub(super) struct Store {
        store: Retained<EKEventStore>,
        observer: Retained<ProtocolObject<dyn NSObjectProtocol>>,
    }

    impl Drop for Store {
        fn drop(&mut self) {
            let observer: &AnyObject = self.observer.as_ref();
            // SAFETY: `observer` is the token `addObserverForName:…` returned on the default center.
            unsafe { NSNotificationCenter::defaultCenter().removeObserver(observer) };
        }
    }

    impl Store {
        fn open(on_change: Arc<dyn Fn() + Send + Sync>) -> Store {
            // SAFETY: plain alloc/init; the store is only ever used on this thread.
            let store = unsafe { EKEventStore::new() };
            let block: RcBlock<dyn Fn(NonNull<NSNotification>)> =
                RcBlock::new(move |_note: NonNull<NSNotification>| on_change());
            let object: &AnyObject = &store;
            // SAFETY: the name is EventKit's immutable notification constant, the object is the
            // store, a nil queue runs the block on the posting thread (it only calls the
            // `Send + Sync` callback), and the center copies the block.
            let observer = unsafe {
                NSNotificationCenter::defaultCenter().addObserverForName_object_queue_usingBlock(
                    Some(EKEventStoreChangedNotification),
                    Some(object),
                    None,
                    &block,
                )
            };
            Store { store, observer }
        }

        pub(super) fn request_access(&self, entity: EKEntityType) -> Access {
            let (granted, answer) = mpsc::channel::<()>();
            let block: RcBlock<dyn Fn(Bool, *mut NSError)> =
                RcBlock::new(move |_granted: Bool, _error: *mut NSError| {
                    let _ = granted.send(());
                });
            let handler = RcBlock::as_ptr(&block);
            let full = if entity == EKEntityType::Reminder {
                sel!(requestFullAccessToRemindersWithCompletion:)
            } else {
                sel!(requestFullAccessToEventsWithCompletion:)
            };
            if self.store.respondsToSelector(full) {
                // SAFETY: the selector exists (macOS 14+); `handler` points to a live block that
                // EventKit copies before returning.
                unsafe {
                    if entity == EKEntityType::Reminder {
                        self.store
                            .requestFullAccessToRemindersWithCompletion(handler);
                    } else {
                        self.store.requestFullAccessToEventsWithCompletion(handler);
                    }
                }
            } else {
                // SAFETY: the pre-macOS 14 API; `handler` points to a live block that EventKit
                // copies before returning.
                #[allow(deprecated)]
                unsafe {
                    self.store
                        .requestAccessToEntityType_completion(entity, handler)
                };
            }
            // On timeout the prompt may still be up; report whatever the status is now.
            let _ = answer.recv_timeout(PROMPT_TIMEOUT);
            // SAFETY: forget cached state so newly accessible calendars show up; no EventKit
            // object outlives a job, so nothing held becomes invalid.
            unsafe { self.store.reset() };
            access(entity)
        }

        pub(super) fn lists(&self) -> Result<Vec<ReminderList>, String> {
            require(EKEntityType::Reminder)?;
            // SAFETY: plain query on the store's own thread.
            let calendars = unsafe { self.store.calendarsForEntityType(EKEntityType::Reminder) };
            let mut lists: Vec<ReminderList> = calendars.to_vec().iter().map(|calendar| list_data(calendar)).collect();
            lists.sort_by_key(|l| !l.writable);
            Ok(lists)
        }

        pub(super) fn ensure_list(
            &self,
            id: Option<&str>,
            title: &str,
        ) -> Result<ReminderList, String> {
            require(EKEntityType::Reminder)?;
            if let Some(calendar) = id.and_then(|id| self.reminder_calendar(id)) {
                return Ok(list_data(&calendar));
            }
            // The chosen list was deleted: Reminders' default list takes its place.
            // SAFETY: plain query and property read on the store's own thread.
            if id.is_some()
                && let Some(calendar) = unsafe { self.store.defaultCalendarForNewReminders() }
                && unsafe { calendar.allowsContentModifications() }
            {
                return Ok(list_data(&calendar));
            }
            // A writable list with that title already exists (another vault's,
            // or one made before): use it rather than making a second one.
            // SAFETY: plain query and property reads on the store's own thread.
            let existing = unsafe { self.store.calendarsForEntityType(EKEntityType::Reminder) }
                .to_vec()
                .into_iter()
                .find(|c| unsafe { c.allowsContentModifications() && c.title().to_string() == title });
            if let Some(calendar) = existing {
                return Ok(list_data(&calendar));
            }

            // Candidate accounts: the default list's first, then any that already hold lists.
            let mut sources: Vec<Retained<EKSource>> = Vec::new();
            // SAFETY: plain queries on the store's own thread.
            if let Some(source) = unsafe { self.store.defaultCalendarForNewReminders() }
                .and_then(|calendar| unsafe { calendar.source() })
            {
                sources.push(source);
            }
            // SAFETY: plain query on the store's own thread.
            for source in unsafe { self.store.sources() }.to_vec() {
                // SAFETY: plain property read.
                let holds_lists =
                    unsafe { source.calendarsForEntityType(EKEntityType::Reminder) }.count() > 0;
                if holds_lists {
                    sources.push(source);
                }
            }

            let mut seen = HashSet::new();
            let mut error = String::from("No account can hold reminder lists");
            for source in sources {
                // SAFETY: plain property read.
                if !seen.insert(unsafe { source.sourceIdentifier() }.to_string()) {
                    continue;
                }
                // SAFETY: a new reminder calendar in this store, configured and saved on its thread.
                let saved = unsafe {
                    let calendar = EKCalendar::calendarForEntityType_eventStore(
                        EKEntityType::Reminder,
                        &self.store,
                    );
                    calendar.setTitle(&NSString::from_str(title));
                    calendar.setSource(Some(&source));
                    self.store
                        .saveCalendar_commit_error(&calendar, true)
                        .map(|()| calendar)
                };
                match saved {
                    Ok(calendar) => return Ok(list_data(&calendar)),
                    Err(err) => error = describe(&err),
                }
            }
            Err(error)
        }

        pub(super) fn list_exists(&self, id: &str) -> Result<bool, String> {
            require(EKEntityType::Reminder)?;
            Ok(self.reminder_calendar(id).is_some())
        }

        pub(super) fn get(
            &self,
            keys: &[ReminderKey],
        ) -> Result<Vec<Option<ReminderData>>, String> {
            require(EKEntityType::Reminder)?;
            let mut found: Vec<Option<ReminderData>> = keys
                .iter()
                .map(|key| {
                    self.reminder(&key.identifier)
                        .map(|reminder| reminder_data(&reminder))
                })
                .collect();

            let fallback: Vec<usize> = (0..keys.len())
                .filter(|&i| {
                    found[i].is_none()
                        && (non_empty(&keys[i].external_id).is_some()
                            || non_empty(&keys[i].url).is_some())
                })
                .collect();
            if fallback.is_empty() {
                return Ok(found);
            }

            let all = self.fetch_all_reminders()?;
            let mut by_external: HashMap<String, usize> = HashMap::new();
            let mut by_url: HashMap<String, usize> = HashMap::new();
            for (index, reminder) in all.iter().enumerate() {
                // SAFETY: plain property read.
                if let Some(id) = unsafe { reminder.calendarItemExternalIdentifier() } {
                    by_external.entry(id.to_string()).or_insert(index);
                }
                if let Some(url) = item_url(reminder) {
                    by_url.entry(url).or_insert(index);
                }
            }
            for i in fallback {
                let key = &keys[i];
                let index = non_empty(&key.external_id)
                    .and_then(|id| by_external.get(id))
                    .or_else(|| non_empty(&key.url).and_then(|url| by_url.get(url)));
                found[i] = index.map(|&index| reminder_data(&all[index]));
            }
            Ok(found)
        }

        pub(super) fn create(
            &self,
            list_id: &str,
            patch: &ReminderPatch,
        ) -> Result<ReminderData, String> {
            require(EKEntityType::Reminder)?;
            helpers::validate(patch)?;
            let url = parse_url(patch)?;
            let calendar = self
                .reminder_calendar(list_id)
                .ok_or_else(|| "The reminder list no longer exists".to_string())?;
            // SAFETY: plain property read.
            if !unsafe { calendar.allowsContentModifications() } {
                return Err("The reminder list is read-only".into());
            }
            // SAFETY: a new reminder in this store, configured on its thread.
            let reminder = unsafe {
                let reminder = EKReminder::reminderWithEventStore(&self.store);
                reminder.setCalendar(Some(&calendar));
                reminder
            };
            apply(&reminder, patch, url);
            // SAFETY: saving a reminder that belongs to this store.
            unsafe { self.store.saveReminder_commit_error(&reminder, true) }
                .map_err(|err| describe(&err))?;
            Ok(reminder_data(&reminder))
        }

        pub(super) fn update(
            &self,
            identifier: &str,
            patch: &ReminderPatch,
        ) -> Result<ReminderData, String> {
            require(EKEntityType::Reminder)?;
            helpers::validate(patch)?;
            let url = parse_url(patch)?;
            let reminder = self
                .reminder(identifier)
                .ok_or_else(|| "The reminder no longer exists".to_string())?;
            if let Some(list) = &patch.list {
                let calendar = self
                    .reminder_calendar(list)
                    .ok_or_else(|| "The reminder list no longer exists".to_string())?;
                // SAFETY: plain property reads and a setter on this thread's store.
                unsafe {
                    if !calendar.allowsContentModifications() {
                        return Err("The reminder list is read-only".into());
                    }
                    let current = reminder.calendar().map(|c| c.calendarIdentifier().to_string());
                    if current.as_deref() != Some(list.as_str()) {
                        reminder.setCalendar(Some(&calendar));
                    }
                }
            }
            apply(&reminder, patch, url);
            // SAFETY: plain property read.
            if unsafe { reminder.hasChanges() } {
                // SAFETY: saving a reminder that belongs to this store.
                if let Err(err) = unsafe { self.store.saveReminder_commit_error(&reminder, true) } {
                    // The store hands out the same object again later; drop the failed edits.
                    // SAFETY: discards unsaved changes on an existing reminder.
                    unsafe { reminder.rollback() };
                    return Err(describe(&err));
                }
            }
            Ok(reminder_data(&reminder))
        }

        pub(super) fn delete(&self, identifier: &str) -> Result<(), String> {
            require(EKEntityType::Reminder)?;
            let Some(reminder) = self.reminder(identifier) else {
                return Ok(());
            };
            // SAFETY: removing a reminder that belongs to this store.
            unsafe { self.store.removeReminder_commit_error(&reminder, true) }
                .map_err(|err| describe(&err))
        }

        pub(super) fn delete_list(&self, id: &str) -> Result<(), String> {
            require(EKEntityType::Reminder)?;
            let Some(calendar) = self.reminder_calendar(id) else {
                return Ok(());
            };
            // SAFETY: removing a calendar that belongs to this store, on its thread.
            unsafe { self.store.removeCalendar_commit_error(&calendar, true) }
                .map_err(|err| describe(&err))
        }

        pub(super) fn events(
            &self,
            from: NaiveDate,
            to: NaiveDate,
        ) -> Result<Vec<CalendarEvent>, String> {
            require(EKEntityType::Event)?;
            let Some(after) = to.succ_opt().filter(|_| from <= to) else {
                return Ok(Vec::new());
            };
            let (start, end) = (
                helpers::local_midnight(from),
                helpers::local_midnight(after),
            );
            let start_date = NSDate::dateWithTimeIntervalSince1970(start);
            let end_date = NSDate::dateWithTimeIntervalSince1970(end);
            // SAFETY: predicate built by this store, on its thread.
            let predicate = unsafe {
                self.store
                    .predicateForEventsWithStartDate_endDate_calendars(&start_date, &end_date, None)
            };
            // SAFETY: `eventsMatchingPredicate:` takes a store-made predicate and may return nil,
            // which the `Option` return type handles.
            let events: Option<Retained<NSArray<EKEvent>>> =
                unsafe { msg_send![&*self.store, eventsMatchingPredicate: &*predicate] };
            let mut events: Vec<CalendarEvent> = events
                .map(|events| events.to_vec())
                .unwrap_or_default()
                .iter()
                .filter_map(|event| event_data(event))
                .filter(|event| helpers::overlaps(event.start, event.end, start, end))
                .collect();
            events.sort_by(|a, b| {
                a.start
                    .total_cmp(&b.start)
                    .then(a.end.total_cmp(&b.end))
                    .then_with(|| a.title.cmp(&b.title))
            });
            Ok(events)
        }

        /// The reminder calendar with `id`, if it exists.
        fn reminder_calendar(&self, id: &str) -> Option<Retained<EKCalendar>> {
            if id.is_empty() {
                return None;
            }
            // SAFETY: plain lookup on the store's own thread.
            let calendar = unsafe { self.store.calendarWithIdentifier(&NSString::from_str(id)) }?;
            // SAFETY: plain property read.
            let types = unsafe { calendar.allowedEntityTypes() };
            types.contains(EKEntityMask::Reminder).then_some(calendar)
        }

        /// The reminder with `identifier`, refreshed from the database; `None` if there is no such
        /// reminder or it can no longer be refreshed.
        fn reminder(&self, identifier: &str) -> Option<Retained<EKReminder>> {
            if identifier.is_empty() {
                return None;
            }
            // SAFETY: plain lookup on the store's own thread.
            let item = unsafe {
                self.store
                    .calendarItemWithIdentifier(&NSString::from_str(identifier))
            }?;
            let reminder = item.downcast::<EKReminder>().ok()?;
            // SAFETY: refreshing an object of this store on its thread.
            unsafe { reminder.refresh() }.then_some(reminder)
        }

        /// Every reminder in every list, fetched once.
        fn fetch_all_reminders(&self) -> Result<Vec<Retained<EKReminder>>, String> {
            /// The fetched array, moved from EventKit's callback queue to the EventKit thread.
            struct Fetched(Option<Retained<NSArray<EKReminder>>>);
            // SAFETY: the callback hands the array over and keeps no reference to it; it is only
            // used on the EventKit thread afterwards, never concurrently.
            unsafe impl Send for Fetched {}

            let (sender, answer) = mpsc::channel::<Fetched>();
            let block: RcBlock<dyn Fn(*mut NSArray<EKReminder>)> =
                RcBlock::new(move |reminders: *mut NSArray<EKReminder>| {
                    // SAFETY: EventKit passes a valid array or nil; retaining keeps it alive.
                    let reminders = unsafe { Retained::retain(reminders) };
                    let _ = sender.send(Fetched(reminders));
                });
            // SAFETY: store-made predicate and a live completion block that EventKit copies.
            let request = unsafe {
                let predicate = self.store.predicateForRemindersInCalendars(None);
                self.store
                    .fetchRemindersMatchingPredicate_completion(&predicate, &block)
            };
            match answer.recv_timeout(CALLBACK_TIMEOUT) {
                Ok(Fetched(Some(reminders))) => Ok(reminders.to_vec()),
                Ok(Fetched(None)) => Err("EventKit could not fetch reminders".into()),
                Err(_) => {
                    // SAFETY: `request` is the token this fetch returned.
                    unsafe { self.store.cancelFetchRequest(&request) };
                    Err("Timed out fetching reminders".into())
                }
            }
        }
    }

    /// Write the fields of `patch` that differ from the reminder's current values. `url` is the
    /// patch's URL, already parsed.
    fn apply(reminder: &EKReminder, patch: &ReminderPatch, url: Option<Option<Retained<NSURL>>>) {
        if let Some(title) = &patch.title
            && item_title(reminder) != *title
        {
            // SAFETY: property setter on a reminder of this thread's store.
            unsafe { reminder.setTitle(Some(&NSString::from_str(title))) };
        }
        if let Some(day) = patch.day {
            set_day(reminder, day);
        }
        // SAFETY: property accessors on a reminder of this thread's store. `setCompleted:` is only
        // called on a real change, so an existing completion date is never reset to now.
        unsafe {
            if let Some(completed) = patch.completed
                && reminder.isCompleted() != completed
            {
                reminder.setCompleted(completed);
            }
            if let Some(priority) = patch.priority.map(NSUInteger::from)
                && reminder.priority() != priority
            {
                reminder.setPriority(priority);
            }
        }
        if let Some(url) = url {
            let wanted = url
                .as_deref()
                .and_then(|url| url.absoluteString())
                .map(|s| s.to_string());
            if wanted != item_url(reminder) {
                // SAFETY: property setter on a reminder of this thread's store.
                unsafe { reminder.setURL(url.as_deref()) };
            }
        }
    }

    /// Set (or with `None` clear) the reminder's due day, keeping its time of day and moving its
    /// start date and absolute alarms along.
    fn set_day(reminder: &EKReminder, day: Option<NaiveDate>) {
        // SAFETY: property reads on a reminder of this thread's store.
        let (due, start) =
            unsafe { (reminder.dueDateComponents(), reminder.startDateComponents()) };
        let old_day = due.as_deref().and_then(components_day);
        let Some(day) = day else {
            // SAFETY: property setters on a reminder of this thread's store.
            unsafe {
                if due.is_some() {
                    reminder.setDueDateComponents(None);
                }
                if start.is_some() {
                    reminder.setStartDateComponents(None);
                }
                for alarm in alarms(reminder) {
                    if alarm.absoluteDate().is_some() {
                        reminder.removeAlarm(&alarm);
                    }
                }
            }
            return;
        };
        if old_day == Some(day) {
            return;
        }
        // SAFETY: property setter on a reminder of this thread's store.
        unsafe { reminder.setDueDateComponents(Some(&moved_components(due.as_deref(), day))) };
        let Some(old_day) = old_day else {
            return;
        };
        let days = day.signed_duration_since(old_day).num_days();
        if let Some(start) = start.as_deref()
            && let Some(start_day) =
                components_day(start).and_then(|d| helpers::shift_date(d, days))
        {
            // SAFETY: property setter on a reminder of this thread's store.
            unsafe {
                reminder.setStartDateComponents(Some(&moved_components(Some(start), start_day)))
            };
        }
        shift_alarms(reminder, days);
    }

    /// Move every absolute alarm of `reminder` by `days` calendar days.
    fn shift_alarms(reminder: &EKReminder, days: i64) {
        let alarms = alarms(reminder);
        // SAFETY: property reads on alarms of a reminder of this thread's store.
        if days == 0
            || !alarms
                .iter()
                .any(|alarm| unsafe { alarm.absoluteDate() }.is_some())
        {
            return;
        }
        // Alarms are replaced with edited copies: setting the list is what EventKit tracks as a
        // change, and an alarm object may only belong to one item.
        let shifted: Vec<Retained<EKAlarm>> = alarms
            .iter()
            .map(|alarm| {
                let copy = alarm.copy();
                // SAFETY: property read on an alarm owned by this thread.
                if let Some(date) = unsafe { alarm.absoluteDate() } {
                    let when = helpers::shift_days(date.timeIntervalSince1970(), days);
                    let when = NSDate::dateWithTimeIntervalSince1970(when);
                    // SAFETY: property setter on a fresh, unattached alarm copy.
                    unsafe { copy.setAbsoluteDate(Some(&when)) };
                }
                copy
            })
            .collect();
        // SAFETY: property setter on a reminder of this thread's store.
        unsafe { reminder.setAlarms(Some(&NSArray::from_retained_slice(&shifted))) };
    }

    /// The reminder's alarms (empty when it has none).
    fn alarms(reminder: &EKReminder) -> Vec<Retained<EKAlarm>> {
        // SAFETY: property read on a reminder of this thread's store.
        unsafe { reminder.alarms() }
            .map(|alarms| alarms.to_vec())
            .unwrap_or_default()
    }

    /// Gregorian components for `day`, keeping `old`'s hour, minute and time zone when it has a
    /// time; date-only (all-day, floating) otherwise.
    fn moved_components(
        old: Option<&NSDateComponents>,
        day: NaiveDate,
    ) -> Retained<NSDateComponents> {
        let components = NSDateComponents::new();
        // EventKit raises an exception for due components with a non-Gregorian calendar.
        // SAFETY: reading an immutable Foundation constant.
        let gregorian =
            NSCalendar::calendarWithIdentifier(unsafe { NSCalendarIdentifierGregorian });
        components.setCalendar(gregorian.as_deref());
        components.setYear(day.year() as NSInteger);
        components.setMonth(day.month() as NSInteger);
        components.setDay(day.day() as NSInteger);
        if let Some(old) = old.filter(|old| old.hour() != UNDEFINED) {
            components.setHour(old.hour());
            components.setMinute(if old.minute() == UNDEFINED {
                0
            } else {
                old.minute()
            });
            let zone: Option<Retained<NSTimeZone>> = old.timeZone();
            components.setTimeZone(zone.as_deref());
        }
        components
    }

    fn components_day(components: &NSDateComponents) -> Option<NaiveDate> {
        helpers::date_from_parts(components.year(), components.month(), components.day())
    }

    fn reminder_data(reminder: &EKReminder) -> ReminderData {
        // SAFETY: property reads on a reminder of this thread's store.
        unsafe {
            let due = reminder.dueDateComponents();
            ReminderData {
                identifier: reminder.calendarItemIdentifier().to_string(),
                external_id: reminder
                    .calendarItemExternalIdentifier()
                    .map(|id| id.to_string()),
                list_id: reminder
                    .calendar()
                    .map(|calendar| calendar.calendarIdentifier().to_string())
                    .unwrap_or_default(),
                title: item_title(reminder),
                day: due.as_deref().and_then(components_day),
                time: due
                    .as_deref()
                    .and_then(|due| helpers::time_from_parts(due.hour(), due.minute())),
                completed: reminder.isCompleted(),
                completion_day: reminder
                    .completionDate()
                    .and_then(|date| helpers::local_day(date.timeIntervalSince1970())),
                priority: reminder.priority().min(9) as u8,
                url: item_url(reminder),
                modified: reminder
                    .lastModifiedDate()
                    .map(|date| date.timeIntervalSince1970()),
            }
        }
    }

    fn list_data(calendar: &EKCalendar) -> ReminderList {
        // SAFETY: property reads on a calendar of this thread's store.
        unsafe {
            ReminderList {
                id: calendar.calendarIdentifier().to_string(),
                title: calendar.title().to_string(),
                source: calendar
                    .source()
                    .map(|source| source.title().to_string())
                    .unwrap_or_default(),
                writable: calendar.allowsContentModifications(),
                color: calendar_color(calendar),
            }
        }
    }

    fn event_data(event: &EKEvent) -> Option<CalendarEvent> {
        // SAFETY: `startDate`/`endDate` are declared null_unspecified, so they are received as
        // `Option` instead of trusting the non-null binding.
        let (start, end): (Option<Retained<NSDate>>, Option<Retained<NSDate>>) =
            unsafe { (msg_send![event, startDate], msg_send![event, endDate]) };
        let start = start?.timeIntervalSince1970();
        let end = end.map_or(start, |end| end.timeIntervalSince1970());
        // SAFETY: property reads on an event of this thread's store.
        let calendar = unsafe { event.calendar() };
        Some(CalendarEvent {
            title: item_title(event),
            start,
            end,
            // SAFETY: property read.
            all_day: unsafe { event.isAllDay() },
            color: calendar.as_deref().and_then(calendar_color).unwrap_or(GREY),
            // SAFETY: property read.
            calendar: calendar
                .map(|calendar| unsafe { calendar.title() }.to_string())
                .unwrap_or_default(),
        })
    }

    /// The calendar's colour in sRGB.
    fn calendar_color(calendar: &EKCalendar) -> Option<[f32; 3]> {
        // SAFETY: `color` is received as `Option` in case EventKit returns nil despite the
        // non-null declaration.
        let color: Option<Retained<NSColor>> = unsafe { msg_send![calendar, color] };
        let srgb = color?.colorUsingColorSpace(&NSColorSpace::sRGBColorSpace())?;
        Some(
            [
                srgb.redComponent(),
                srgb.greenComponent(),
                srgb.blueComponent(),
            ]
            .map(helpers::unit),
        )
    }

    /// The item's title (EventKit's `title` is null_resettable; nil reads as empty).
    fn item_title(item: &EKCalendarItem) -> String {
        // SAFETY: `title` is received as `Option` so a nil can never panic.
        let title: Option<Retained<NSString>> = unsafe { msg_send![item, title] };
        title.map(|title| title.to_string()).unwrap_or_default()
    }

    fn item_url(item: &EKCalendarItem) -> Option<String> {
        // SAFETY: property read on an item of this thread's store.
        let url = unsafe { item.URL() }?;
        url.absoluteString().map(|url| url.to_string())
    }

    /// The patch's URL as an `NSURL`: `None` keeps the current one, `Some(None)` clears it.
    fn parse_url(patch: &ReminderPatch) -> Result<Option<Option<Retained<NSURL>>>, String> {
        match &patch.url {
            None => Ok(None),
            Some(None) => Ok(Some(None)),
            Some(Some(url)) if url.trim().is_empty() => Ok(Some(None)),
            Some(Some(url)) => NSURL::URLWithString(&NSString::from_str(url))
                .map(|url| Some(Some(url)))
                .ok_or_else(|| format!("Invalid URL: {url}")),
        }
    }

    fn non_empty(value: &Option<String>) -> Option<&str> {
        value.as_deref().filter(|value| !value.is_empty())
    }

    fn describe(error: &NSError) -> String {
        error.localizedDescription().to_string()
    }
}

#[cfg(test)]
mod tests {
    use chrono::{DateTime, Local, NaiveDate};

    use super::ReminderPatch;
    use super::helpers::*;

    fn date(y: i32, m: u32, d: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(y, m, d).unwrap()
    }

    #[test]
    fn date_parts() {
        assert_eq!(date_from_parts(2026, 11, 13), Some(date(2026, 11, 13)));
        assert_eq!(date_from_parts(UNDEFINED, 11, 13), None);
        assert_eq!(date_from_parts(2026, UNDEFINED, 13), None);
        assert_eq!(date_from_parts(2026, 2, 30), None);
        assert_eq!(date_from_parts(2026, -1, 3), None);
    }

    #[test]
    fn time_parts() {
        assert_eq!(time_from_parts(UNDEFINED, UNDEFINED), None);
        assert_eq!(time_from_parts(UNDEFINED, 30), None);
        assert_eq!(time_from_parts(9, 30), Some((9, 30)));
        assert_eq!(time_from_parts(0, UNDEFINED), Some((0, 0)));
        assert_eq!(time_from_parts(24, 0), None);
        assert_eq!(time_from_parts(-1, 0), None);
    }

    #[test]
    fn midnight_is_start_of_local_day() {
        for day in [
            date(2026, 1, 1),
            date(2026, 3, 8),
            date(2026, 3, 29),
            date(2026, 9, 6),
            date(2026, 10, 25),
        ] {
            let start = local_midnight(day);
            assert_eq!(local_day(start), Some(day));
            assert_eq!(local_day(start - 1.0), day.pred_opt());
        }
    }

    #[test]
    fn local_day_of_timestamp() {
        let now = Local::now();
        assert_eq!(local_day(now.timestamp() as f64), Some(now.date_naive()));
        assert_eq!(local_day(f64::NAN), None);
    }

    #[test]
    fn shifting_days_keeps_wall_clock_time() {
        let wall = |ts: f64| {
            DateTime::from_timestamp(ts as i64, 0)
                .unwrap()
                .with_timezone(&Local)
                .time()
        };
        let start = local_midnight(date(2026, 3, 20)) + 9.5 * 3600.0 + 0.25;
        for days in [-40, -1, 1, 7, 40, 200] {
            let moved = shift_days(start, days);
            assert_eq!(wall(moved), wall(start), "{days} days");
            assert_eq!(local_day(moved), shift_date(date(2026, 3, 20), days));
            assert_eq!(moved.fract(), start.fract());
            assert_eq!(shift_days(moved, -days), start);
        }
        assert_eq!(shift_days(start, 0), start);
    }

    #[test]
    fn date_shift() {
        assert_eq!(shift_date(date(2026, 2, 27), 2), Some(date(2026, 3, 1)));
        assert_eq!(shift_date(date(2026, 1, 1), -1), Some(date(2025, 12, 31)));
        assert_eq!(shift_date(date(2026, 1, 1), i64::MAX), None);
    }

    #[test]
    fn overlap() {
        assert!(overlaps(5.0, 15.0, 10.0, 20.0));
        assert!(overlaps(15.0, 25.0, 10.0, 20.0));
        assert!(overlaps(10.0, 10.0, 10.0, 20.0));
        assert!(!overlaps(0.0, 10.0, 10.0, 20.0));
        assert!(!overlaps(20.0, 30.0, 10.0, 20.0));
    }

    #[test]
    fn patch_validation() {
        let patch = |priority| ReminderPatch {
            priority: Some(priority),
            ..Default::default()
        };
        assert!(validate(&patch(0)).is_ok());
        assert!(validate(&patch(9)).is_ok());
        assert!(validate(&patch(10)).is_err());
        assert!(validate(&ReminderPatch::default()).is_ok());
    }

    #[test]
    fn colour_components() {
        assert_eq!(unit(0.5), 0.5);
        assert_eq!(unit(-0.1), 0.0);
        assert_eq!(unit(1.2), 1.0);
        assert_eq!(unit(f64::NAN), 0.0);
    }
}
