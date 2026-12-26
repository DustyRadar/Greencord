use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::path::Path;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

use mtp_core::{diagnose, MtpError, MtpSession};
use serde::Serialize;
use tokio::runtime::Runtime;

pub struct GreencordSession {
    rt: Runtime,
    session: Mutex<MtpSession>,
}

pub struct GreencordCancelToken {
    cancelled: AtomicBool,
}

#[derive(Serialize)]
struct ErrorPayload {
    kind: &'static str,
    message: String,
    code: Option<u16>,
}

#[derive(Serialize)]
struct SessionInfoPayload {
    usb: mtp_core::DiscoveredDevice,
    mtp: Option<mtp_core::MtpDeviceInfo>,
    supports_partial_64: bool,
    supports_prop_list: bool,
    supports_android_edit: bool,
}

pub type ProgressCb = Option<extern "C" fn(u64, u64, *mut c_void)>;

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s).unwrap_or_else(|_| CString::new("invalid string").unwrap()).into_raw()
}

fn write_error(out_error: *mut *mut c_char, err: &MtpError) {
    if out_error.is_null() {
        return;
    }
    let (kind, code) = match err {
        MtpError::DeviceNotFound => ("not_found", None),
        MtpError::InterfaceBusy => ("interface_busy", None),
        MtpError::PermissionDenied(_) => ("permission_denied", None),
        MtpError::Disconnected => ("disconnected", None),
        MtpError::Timeout => ("timeout", None),
        MtpError::Stalled => ("stalled", None),
        MtpError::Cancelled => ("cancelled", None),
        MtpError::Unsupported(_) => ("unsupported", None),
        MtpError::DeviceResponse { code, .. } => ("device_response", Some(*code)),
        MtpError::Usb(_) => ("usb", None),
        MtpError::Protocol(_) => ("protocol", None),
        MtpError::Io(_) => ("io", None),
    };
    let json = serde_json::to_string(&ErrorPayload {
        kind,
        message: err.to_string(),
        code,
    })
    .unwrap_or_else(|_| format!(r#"{{"kind":"unknown","message":"{}"}}"#, err));
    unsafe {
        *out_error = to_c_string(json);
    }
}

fn write_raw_error(out_error: *mut *mut c_char, msg: &str) {
    if out_error.is_null() {
        return;
    }
    let json = serde_json::to_string(&ErrorPayload {
        kind: "internal",
        message: msg.to_string(),
        code: None,
    })
    .unwrap_or_else(|_| r#"{"kind":"internal","message":"error"}"#.to_string());
    unsafe {
        *out_error = to_c_string(json);
    }
}

fn bytes_to_heap(data: Vec<u8>, out_len: *mut usize) -> *mut u8 {
    let mut boxed = data.into_boxed_slice();
    let len = boxed.len();
    let ptr = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    if !out_len.is_null() {
        unsafe { *out_len = len };
    }
    ptr
}

#[no_mangle]
pub extern "C" fn gc_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_free_bytes(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        unsafe {
            let slice = std::ptr::slice_from_raw_parts_mut(ptr, len);
            let _ = Box::from_raw(slice);
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_diagnose_json() -> *mut c_char {
    match diagnose() {
        Ok(report) => to_c_string(serde_json::to_string(&report).unwrap_or_else(|_| "{}".into())),
        Err(e) => to_c_string(format!(r#"{{"error":{:?}}}"#, e.to_string())),
    }
}

#[no_mangle]
pub extern "C" fn gc_session_connect(
    serial_or_null: *const c_char,
    out_error_json: *mut *mut c_char,
) -> *mut GreencordSession {
    let serial = if serial_or_null.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(serial_or_null).to_str().ok() }
    };
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            write_raw_error(out_error_json, &format!("Failed to create runtime: {e}"));
            return ptr::null_mut();
        }
    };

    match rt.block_on(MtpSession::connect(serial)) {
        Ok(session) => Box::into_raw(Box::new(GreencordSession {
            rt,
            session: Mutex::new(session),
        })),
        Err(e) => {
            write_error(out_error_json, &e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_session_close(session: *mut GreencordSession) {
    if session.is_null() {
        return;
    }
    let boxed = unsafe { Box::from_raw(session) };
    if let Ok(mut guard) = boxed.session.lock() {
        boxed.rt.block_on(guard.close());
    };
}

#[no_mangle]
pub extern "C" fn gc_session_info_json(session: *mut GreencordSession) -> *mut c_char {
    if session.is_null() {
        return to_c_string("{}".into());
    }
    let s = unsafe { &*session };
    let Ok(guard) = s.session.lock() else {
        return to_c_string("{}".into());
    };
    let mtp = guard.device_info.clone();
    let payload = SessionInfoPayload {
        usb: guard.usb_info().clone(),
        supports_partial_64: mtp.as_ref().map(|d| d.supports_partial_object_64()).unwrap_or(false),
        supports_prop_list: mtp.as_ref().map(|d| d.supports_object_prop_list()).unwrap_or(false),
        supports_android_edit: mtp.as_ref().map(|d| d.supports_android_edit()).unwrap_or(false),
        mtp,
    };
    to_c_string(serde_json::to_string(&payload).unwrap_or_else(|_| "{}".into()))
}

#[no_mangle]
pub extern "C" fn gc_session_storages_json(
    session: *mut GreencordSession,
    out_error: *mut *mut c_char,
) -> *mut c_char {
    if session.is_null() {
        write_raw_error(out_error, "Session is null");
        return ptr::null_mut();
    }
    let s = unsafe { &*session };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return ptr::null_mut();
    };
    let res = s.rt.block_on(async {
        let ids = guard.get_storage_ids().await?;
        let mut vols = Vec::with_capacity(ids.len());
        for id in ids {
            if let Ok(info) = guard.get_storage_info(id).await {
                vols.push(info);
            }
        }
        Ok::<_, MtpError>(vols)
    });
    match res {
        Ok(vols) => to_c_string(serde_json::to_string(&vols).unwrap_or_else(|_| "[]".into())),
        Err(e) => {
            write_error(out_error, &e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_list_directory_json(
    session: *mut GreencordSession,
    storage_id: u32,
    parent_handle: u32,
    cancel_token: *const GreencordCancelToken,
    out_error: *mut *mut c_char,
) -> *mut c_char {
    if session.is_null() {
        write_raw_error(out_error, "Session is null");
        return ptr::null_mut();
    }
    let s = unsafe { &*session };
    let dummy = AtomicBool::new(false);
    let cancel_ref = if cancel_token.is_null() {
        &dummy
    } else {
        unsafe { &(*cancel_token).cancelled }
    };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return ptr::null_mut();
    };
    match s.rt.block_on(guard.list_directory_cancellable(storage_id, parent_handle, cancel_ref)) {
        Ok(items) => to_c_string(serde_json::to_string(&items).unwrap_or_else(|_| "[]".into())),
        Err(e) => {
            write_error(out_error, &e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_get_thumbnail(
    session: *mut GreencordSession,
    object_handle: u32,
    out_len: *mut usize,
    out_error: *mut *mut c_char,
) -> *mut u8 {
    if session.is_null() {
        write_raw_error(out_error, "Session is null");
        return ptr::null_mut();
    }
    let s = unsafe { &*session };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return ptr::null_mut();
    };
    match s.rt.block_on(guard.get_thumbnail(object_handle)) {
        Ok(bytes) => bytes_to_heap(bytes, out_len),
        Err(e) => {
            write_error(out_error, &e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_read_range(
    session: *mut GreencordSession,
    object_handle: u32,
    offset: u64,
    max_bytes: u32,
    out_len: *mut usize,
    out_error: *mut *mut c_char,
) -> *mut u8 {
    if session.is_null() {
        write_raw_error(out_error, "Session is null");
        return ptr::null_mut();
    }
    let s = unsafe { &*session };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return ptr::null_mut();
    };
    match s
        .rt
        .block_on(guard.read_range(object_handle, offset, max_bytes))
    {
        Ok(bytes) => bytes_to_heap(bytes, out_len),
        Err(e) => {
            write_error(out_error, &e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_cancel_token_new() -> *mut GreencordCancelToken {
    Box::into_raw(Box::new(GreencordCancelToken {
        cancelled: AtomicBool::new(false),
    }))
}

#[no_mangle]
pub extern "C" fn gc_cancel_token_cancel(token: *mut GreencordCancelToken) {
    if !token.is_null() {
        unsafe { (*token).cancelled.store(true, Ordering::Relaxed) };
    }
}

#[no_mangle]
pub extern "C" fn gc_cancel_token_free(token: *mut GreencordCancelToken) {
    if !token.is_null() {
        unsafe {
            let _ = Box::from_raw(token);
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_download_file(
    session: *mut GreencordSession,
    object_handle: u32,
    expected_size: u64,
    dest_path: *const c_char,
    cancel_token: *const GreencordCancelToken,
    progress_cb: ProgressCb,
    progress_ctx: *mut c_void,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() || dest_path.is_null() {
        write_raw_error(out_error, "Invalid arguments");
        return -1;
    }
    let s = unsafe { &*session };
    let Ok(dest_str) = (unsafe { CStr::from_ptr(dest_path).to_str() }) else {
        write_raw_error(out_error, "Invalid UTF-8 destination path");
        return -1;
    };
    let dummy = AtomicBool::new(false);
    let cancel_ref = if cancel_token.is_null() {
        &dummy
    } else {
        unsafe { &(*cancel_token).cancelled }
    };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return -1;
    };
    match s.rt.block_on(guard.download_to_file(
        object_handle,
        expected_size,
        Path::new(dest_str),
        cancel_ref,
        |done, total| {
            if let Some(cb) = progress_cb {
                cb(done, total, progress_ctx);
            }
        },
    )) {
        Ok(_) => 0,
        Err(e) => {
            write_error(out_error, &e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_upload_file(
    session: *mut GreencordSession,
    storage_id: u32,
    parent_handle: u32,
    filename: *const c_char,
    src_path: *const c_char,
    cancel_token: *const GreencordCancelToken,
    progress_cb: ProgressCb,
    progress_ctx: *mut c_void,
    out_error: *mut *mut c_char,
) -> u32 {
    if session.is_null() || filename.is_null() || src_path.is_null() {
        write_raw_error(out_error, "Invalid arguments");
        return 0;
    }
    let s = unsafe { &*session };
    let (Ok(name_str), Ok(src_str)) = (
        unsafe { CStr::from_ptr(filename).to_str() },
        unsafe { CStr::from_ptr(src_path).to_str() },
    ) else {
        write_raw_error(out_error, "Invalid UTF-8 arguments");
        return 0;
    };
    let dummy = AtomicBool::new(false);
    let cancel_ref = if cancel_token.is_null() {
        &dummy
    } else {
        unsafe { &(*cancel_token).cancelled }
    };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return 0;
    };
    match s.rt.block_on(guard.upload_from_file(
        storage_id,
        parent_handle,
        name_str,
        Path::new(src_str),
        cancel_ref,
        |done, total| {
            if let Some(cb) = progress_cb {
                cb(done, total, progress_ctx);
            }
        },
    )) {
        Ok(handle) => handle,
        Err(e) => {
            write_error(out_error, &e);
            0
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_create_folder(
    session: *mut GreencordSession,
    storage_id: u32,
    parent_handle: u32,
    name: *const c_char,
    out_error: *mut *mut c_char,
) -> u32 {
    if session.is_null() || name.is_null() {
        write_raw_error(out_error, "Invalid arguments");
        return 0;
    }
    let s = unsafe { &*session };
    let Ok(name_str) = (unsafe { CStr::from_ptr(name).to_str() }) else {
        write_raw_error(out_error, "Invalid UTF-8 folder name");
        return 0;
    };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return 0;
    };
    match s
        .rt
        .block_on(guard.create_folder(storage_id, parent_handle, name_str))
    {
        Ok(handle) => handle,
        Err(e) => {
            write_error(out_error, &e);
            0
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_rename_object(
    session: *mut GreencordSession,
    object_handle: u32,
    new_name: *const c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() || new_name.is_null() {
        write_raw_error(out_error, "Invalid arguments");
        return -1;
    }
    let s = unsafe { &*session };
    let Ok(name_str) = (unsafe { CStr::from_ptr(new_name).to_str() }) else {
        write_raw_error(out_error, "Invalid UTF-8 name");
        return -1;
    };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return -1;
    };
    match s.rt.block_on(guard.rename(object_handle, name_str)) {
        Ok(()) => 0,
        Err(e) => {
            write_error(out_error, &e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_move_object(
    session: *mut GreencordSession,
    object_handle: u32,
    storage_id: u32,
    new_parent_handle: u32,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        write_raw_error(out_error, "Session is null");
        return -1;
    }
    let s = unsafe { &*session };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return -1;
    };
    match s
        .rt
        .block_on(guard.move_object(object_handle, storage_id, new_parent_handle))
    {
        Ok(()) => 0,
        Err(e) => {
            write_error(out_error, &e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_delete_object(
    session: *mut GreencordSession,
    object_handle: u32,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        write_raw_error(out_error, "Session is null");
        return -1;
    }
    let s = unsafe { &*session };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return -1;
    };
    match s.rt.block_on(guard.delete(object_handle)) {
        Ok(()) => 0,
        Err(e) => {
            write_error(out_error, &e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn gc_edit_object_inplace(
    session: *mut GreencordSession,
    object_handle: u32,
    src_path: *const c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() || src_path.is_null() {
        write_raw_error(out_error, "Invalid arguments");
        return -1;
    }
    let s = unsafe { &*session };
    let Ok(src_str) = (unsafe { CStr::from_ptr(src_path).to_str() }) else {
        write_raw_error(out_error, "Invalid UTF-8 path");
        return -1;
    };
    let Ok(mut guard) = s.session.lock() else {
        write_raw_error(out_error, "Session lock poisoned");
        return -1;
    };
    match s
        .rt
        .block_on(guard.edit_object_from_file(object_handle, Path::new(src_str)))
    {
        Ok(()) => 0,
        Err(e) => {
            write_error(out_error, &e);
            -1
        }
    }
}
