//! A thin layer over JavaScriptCore's C API (the system framework).
//!
//! Every value lives in a [`Context`], and a context must only be used on
//! the thread that created it (the plugin host thread). Values passed to
//! native functions are only valid during the call; keep one longer with
//! [`Context::protect`].

#![allow(non_camel_case_types, clippy::upper_case_acronyms)]

use std::ffi::c_void;
use std::ptr;

#[repr(C)]
pub struct OpaqueJSContext(c_void);
#[repr(C)]
pub struct OpaqueJSContextGroup(c_void);
#[repr(C)]
pub struct OpaqueJSString(c_void);
#[repr(C)]
pub struct OpaqueJSValue(c_void);
#[repr(C)]
pub struct OpaqueJSClass(c_void);

pub type JSContextRef = *const OpaqueJSContext;
pub type JSGlobalContextRef = *mut OpaqueJSContext;
pub type JSContextGroupRef = *const OpaqueJSContextGroup;
pub type JSStringRef = *mut OpaqueJSString;
pub type JSValueRef = *const OpaqueJSValue;
pub type JSObjectRef = *mut OpaqueJSValue;
pub type JSClassRef = *mut OpaqueJSClass;

pub type JSObjectCallAsFunctionCallback = unsafe extern "C" fn(
    ctx: JSContextRef,
    function: JSObjectRef,
    this: JSObjectRef,
    argc: usize,
    argv: *const JSValueRef,
    exception: *mut JSValueRef,
) -> JSValueRef;

pub type JSShouldTerminateCallback = unsafe extern "C" fn(ctx: JSContextRef, context: *mut c_void) -> bool;

#[link(name = "JavaScriptCore", kind = "framework")]
unsafe extern "C" {
    fn JSGlobalContextCreate(global_class: JSClassRef) -> JSGlobalContextRef;
    fn JSGlobalContextRelease(ctx: JSGlobalContextRef);
    fn JSGlobalContextSetName(ctx: JSGlobalContextRef, name: JSStringRef);
    fn JSGlobalContextSetInspectable(ctx: JSGlobalContextRef, inspectable: bool);
    fn JSContextGetGlobalContext(ctx: JSContextRef) -> JSGlobalContextRef;
    fn JSContextGetGroup(ctx: JSContextRef) -> JSContextGroupRef;
    // Exported, from JSContextRefPrivate.h.
    fn JSContextGroupSetExecutionTimeLimit(
        group: JSContextGroupRef,
        limit: f64,
        callback: Option<JSShouldTerminateCallback>,
        context: *mut c_void,
    );
    fn JSGlobalContextSetUnhandledRejectionCallback(ctx: JSGlobalContextRef, function: JSObjectRef, exception: *mut JSValueRef);
    fn JSEvaluateScript(
        ctx: JSContextRef,
        script: JSStringRef,
        this: JSObjectRef,
        source_url: JSStringRef,
        starting_line: i32,
        exception: *mut JSValueRef,
    ) -> JSValueRef;
    fn JSGarbageCollect(ctx: JSContextRef);

    fn JSStringCreateWithCharacters(chars: *const u16, len: usize) -> JSStringRef;
    fn JSStringRelease(s: JSStringRef);
    fn JSStringGetLength(s: JSStringRef) -> usize;
    fn JSStringGetCharactersPtr(s: JSStringRef) -> *const u16;

    fn JSValueMakeUndefined(ctx: JSContextRef) -> JSValueRef;
    fn JSValueMakeString(ctx: JSContextRef, s: JSStringRef) -> JSValueRef;
    fn JSValueMakeFromJSONString(ctx: JSContextRef, s: JSStringRef) -> JSValueRef;
    #[cfg(test)]
    fn JSValueCreateJSONString(ctx: JSContextRef, v: JSValueRef, indent: u32, exception: *mut JSValueRef) -> JSStringRef;
    fn JSValueToStringCopy(ctx: JSContextRef, v: JSValueRef, exception: *mut JSValueRef) -> JSStringRef;
    fn JSValueToNumber(ctx: JSContextRef, v: JSValueRef, exception: *mut JSValueRef) -> f64;
    #[cfg(test)]
    fn JSValueIsUndefined(ctx: JSContextRef, v: JSValueRef) -> bool;
    fn JSValueIsString(ctx: JSContextRef, v: JSValueRef) -> bool;
    fn JSValueIsObject(ctx: JSContextRef, v: JSValueRef) -> bool;
    fn JSValueToObject(ctx: JSContextRef, v: JSValueRef, exception: *mut JSValueRef) -> JSObjectRef;
    fn JSValueProtect(ctx: JSContextRef, v: JSValueRef);
    fn JSValueUnprotect(ctx: JSContextRef, v: JSValueRef);

    fn JSObjectMake(ctx: JSContextRef, class: JSClassRef, data: *mut c_void) -> JSObjectRef;
    fn JSObjectMakeFunctionWithCallback(
        ctx: JSContextRef,
        name: JSStringRef,
        callback: Option<JSObjectCallAsFunctionCallback>,
    ) -> JSObjectRef;
    fn JSObjectMakeError(ctx: JSContextRef, argc: usize, argv: *const JSValueRef, exception: *mut JSValueRef) -> JSObjectRef;
    fn JSObjectSetProperty(
        ctx: JSContextRef,
        object: JSObjectRef,
        name: JSStringRef,
        value: JSValueRef,
        attributes: u32,
        exception: *mut JSValueRef,
    );
    fn JSObjectGetProperty(ctx: JSContextRef, object: JSObjectRef, name: JSStringRef, exception: *mut JSValueRef) -> JSValueRef;
    fn JSObjectCallAsFunction(
        ctx: JSContextRef,
        object: JSObjectRef,
        this: JSObjectRef,
        argc: usize,
        argv: *const JSValueRef,
        exception: *mut JSValueRef,
    ) -> JSValueRef;
}

/// An owned JavaScript string.
struct JsString(JSStringRef);

impl JsString {
    fn new(s: &str) -> Self {
        let units: Vec<u16> = s.encode_utf16().collect();
        Self(unsafe { JSStringCreateWithCharacters(units.as_ptr(), units.len()) })
    }

    fn to_rust(s: JSStringRef) -> String {
        unsafe {
            let len = JSStringGetLength(s);
            let ptr = JSStringGetCharactersPtr(s);
            if ptr.is_null() || len == 0 {
                return String::new();
            }
            String::from_utf16_lossy(std::slice::from_raw_parts(ptr, len))
        }
    }
}

impl Drop for JsString {
    fn drop(&mut self) {
        unsafe { JSStringRelease(self.0) }
    }
}

/// A borrowed context: what native functions are called with.
#[derive(Clone, Copy)]
pub struct Ctx(pub JSContextRef);

/// A value in a context.
pub type Value = JSValueRef;

impl Ctx {
    /// The global context this one belongs to (the same for every call
    /// into one plugin), to tell plugins apart in native functions.
    pub fn global(self) -> usize {
        unsafe { JSContextGetGlobalContext(self.0) as usize }
    }

    pub fn undefined(self) -> Value {
        unsafe { JSValueMakeUndefined(self.0) }
    }




    pub fn string(self, s: &str) -> Value {
        let js = JsString::new(s);
        unsafe { JSValueMakeString(self.0, js.0) }
    }

    /// A value from JSON text (`undefined` if it doesn't parse).
    pub fn json(self, text: &str) -> Value {
        let js = JsString::new(text);
        let v = unsafe { JSValueMakeFromJSONString(self.0, js.0) };
        if v.is_null() { self.undefined() } else { v }
    }

    pub fn error(self, message: &str) -> Value {
        let msg = self.string(message);
        unsafe { JSObjectMakeError(self.0, 1, &msg, ptr::null_mut()) as Value }
    }

    #[cfg(test)]
    pub fn is_undefined(self, v: Value) -> bool {
        v.is_null() || unsafe { JSValueIsUndefined(self.0, v) }
    }


    pub fn is_string(self, v: Value) -> bool {
        !v.is_null() && unsafe { JSValueIsString(self.0, v) }
    }

    /// `String(v)`.
    pub fn to_string(self, v: Value) -> String {
        if v.is_null() {
            return String::new();
        }
        let s = unsafe { JSValueToStringCopy(self.0, v, ptr::null_mut()) };
        if s.is_null() {
            return String::new();
        }
        let owned = JsString(s);
        JsString::to_rust(owned.0)
    }

    pub fn to_number(self, v: Value) -> f64 {
        if v.is_null() {
            return f64::NAN;
        }
        unsafe { JSValueToNumber(self.0, v, ptr::null_mut()) }
    }

    /// `JSON.stringify(v)` (`None` for `undefined` and functions).
    #[cfg(test)]
    pub fn to_json(self, v: Value) -> Option<String> {
        if self.is_undefined(v) {
            return None;
        }
        let s = unsafe { JSValueCreateJSONString(self.0, v, 0, ptr::null_mut()) };
        if s.is_null() {
            return None;
        }
        let owned = JsString(s);
        Some(JsString::to_rust(owned.0))
    }

    pub fn object(self, v: Value) -> Option<JSObjectRef> {
        if v.is_null() || !unsafe { JSValueIsObject(self.0, v) } {
            return None;
        }
        let o = unsafe { JSValueToObject(self.0, v, ptr::null_mut()) };
        (!o.is_null()).then_some(o)
    }

    pub fn get(self, object: JSObjectRef, name: &str) -> Value {
        let n = JsString::new(name);
        unsafe { JSObjectGetProperty(self.0, object, n.0, ptr::null_mut()) }
    }

    pub fn set(self, object: JSObjectRef, name: &str, value: Value) {
        let n = JsString::new(name);
        unsafe { JSObjectSetProperty(self.0, object, n.0, value, 0, ptr::null_mut()) }
    }

    pub fn new_object(self) -> JSObjectRef {
        unsafe { JSObjectMake(self.0, ptr::null_mut(), ptr::null_mut()) }
    }

    pub fn function(self, name: &str, callback: JSObjectCallAsFunctionCallback) -> JSObjectRef {
        let n = JsString::new(name);
        unsafe { JSObjectMakeFunctionWithCallback(self.0, n.0, Some(callback)) }
    }

    /// Call `f(args…)`; `Err` with the exception's text (and stack) if it threw.
    pub fn call(self, f: JSObjectRef, args: &[Value]) -> Result<Value, String> {
        let mut exception: JSValueRef = ptr::null();
        let r = unsafe { JSObjectCallAsFunction(self.0, f, ptr::null_mut(), args.len(), args.as_ptr(), &mut exception) };
        if !exception.is_null() {
            return Err(self.describe(exception));
        }
        Ok(r)
    }

    /// An exception as text: its message and, for errors, its stack.
    pub fn describe(self, exception: Value) -> String {
        let message = self.to_string(exception);
        let stack = self.object(exception).map(|o| self.get(o, "stack")).filter(|s| self.is_string(*s)).map(|s| self.to_string(s));
        match stack {
            Some(stack) if !stack.is_empty() => format!("{message}\n{stack}"),
            _ => message,
        }
    }

    /// Run a script with `url` as its name (in stack traces and errors);
    /// the exception it threw on failure.
    pub fn eval_raw(self, source: &str, url: &str) -> Result<Value, Value> {
        let script = JsString::new(source);
        let url = JsString::new(url);
        let mut exception: JSValueRef = ptr::null();
        let r = unsafe { JSEvaluateScript(self.0, script.0, ptr::null_mut(), url.0, 1, &mut exception) };
        if !exception.is_null() {
            return Err(exception);
        }
        Ok(r)
    }

    /// Keep `v` alive until [`Ctx::unprotect`].
    pub fn protect(self, v: Value) {
        unsafe { JSValueProtect(self.0, v) }
    }

    pub fn unprotect(self, v: Value) {
        unsafe { JSValueUnprotect(self.0, v) }
    }
}

/// An owned global context: one per plugin, each in its own group (its own
/// heap), so plugins can't see or break each other.
pub struct Context {
    ctx: JSGlobalContextRef,
}

impl Context {
    /// A new context. `limit_secs` stops any single run of its code that
    /// takes longer (`on_limit` decides; returning `true` stops it).
    pub fn new(name: &str, limit_secs: f64, on_limit: JSShouldTerminateCallback) -> Self {
        let ctx = unsafe { JSGlobalContextCreate(ptr::null_mut()) };
        let n = JsString::new(name);
        unsafe {
            JSGlobalContextSetName(ctx, n.0);
            // Plugin authors can debug with Safari's Web Inspector (Develop menu).
            JSGlobalContextSetInspectable(ctx, cfg!(debug_assertions) || std::env::var_os("SAFIRE_INSPECT").is_some());
            JSContextGroupSetExecutionTimeLimit(JSContextGetGroup(ctx), limit_secs, Some(on_limit), ptr::null_mut());
        }
        Self { ctx }
    }

    pub fn ctx(&self) -> Ctx {
        Ctx(self.ctx)
    }


    /// Run a script; `Err` with the exception if it threw.
    pub fn eval(&self, source: &str, url: &str) -> Result<Value, String> {
        let script = JsString::new(source);
        let url = JsString::new(url);
        let mut exception: JSValueRef = ptr::null();
        let r = unsafe { JSEvaluateScript(self.ctx, script.0, ptr::null_mut(), url.0, 1, &mut exception) };
        if !exception.is_null() {
            return Err(self.ctx().describe(exception));
        }
        Ok(r)
    }

    /// Call `function(promise, reason)` for promises rejected with no handler.
    pub fn on_unhandled_rejection(&self, function: JSObjectRef) {
        unsafe { JSGlobalContextSetUnhandledRejectionCallback(self.ctx, function, ptr::null_mut()) }
    }

    pub fn collect_garbage(&self) {
        unsafe { JSGarbageCollect(self.ctx) }
    }
}

impl Drop for Context {
    fn drop(&mut self) {
        unsafe { JSGlobalContextRelease(self.ctx) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe extern "C" fn stop(_: JSContextRef, _: *mut c_void) -> bool {
        true
    }

    #[test]
    fn evaluates_and_converts() {
        let c = Context::new("test", 2.0, stop);
        let ctx = c.ctx();
        let v = c.eval("({ a: [1, 'два', true], b: null })", "test.js").unwrap();
        assert_eq!(ctx.to_json(v).unwrap(), r#"{"a":[1,"два",true],"b":null}"#);
        let s = c.eval("'émoji 🎉'.length", "test.js").unwrap();
        assert_eq!(ctx.to_number(s), 8.0);
        let err = c.eval("null.x", "test.js").unwrap_err();
        assert!(err.contains("TypeError"), "{err}");
        let parsed = ctx.json(r#"{"x": "y"}"#);
        let o = ctx.object(parsed).unwrap();
        assert_eq!(ctx.to_string(ctx.get(o, "x")), "y");
    }

    #[test]
    fn promise_jobs_run_when_the_call_returns() {
        let c = Context::new("test", 2.0, stop);
        c.eval("globalThis.log = []; Promise.resolve().then(() => log.push('then')); log.push('sync');", "t.js").unwrap();
        let v = c.eval("log.join(',')", "t.js").unwrap();
        assert_eq!(c.ctx().to_string(v), "sync,then");
    }

    #[test]
    fn runaway_code_is_stopped() {
        let c = Context::new("test", 0.2, stop);
        let started = std::time::Instant::now();
        assert!(c.eval("while (true) {}", "loop.js").is_err());
        assert!(started.elapsed().as_secs_f64() < 2.0);
        // The context still works afterwards.
        assert_eq!(c.ctx().to_number(c.eval("1 + 1", "t.js").unwrap()), 2.0);
    }
}
