//! Windows Service Control Manager integration for the LAN node only.
//! The executable, driver and private node.json live in the protected
//! installation directory. SCM start arguments cannot redirect the config.
use crate::{create_tun, load_node, panel};
use std::{
    ffi::c_void,
    io::{Error, Result},
    ptr,
};
use tokio::sync::Notify;
use windows_sys::{
    Win32::{
        Foundation::{ERROR_CALL_NOT_IMPLEMENTED, ERROR_SERVICE_SPECIFIC_ERROR},
        System::Services::*,
    },
    core::w,
};

const NAME: *const u16 = w!("XingxunLAN");
// One SERVICE_WIN32_OWN_PROCESS per dispatcher. notify_one also remembers a
// STOP received between the RUNNING notification and the first poll.
static STOP: Notify = Notify::const_new();

pub fn dispatch() -> Result<()> {
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: NAME.cast_mut(),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    // SAFETY: the table is null-terminated and remains live until SCM returns.
    if unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } == 0 {
        return Err(Error::last_os_error());
    }
    Ok(())
}

unsafe extern "system" fn control(code: u32, _: u32, _: *mut c_void, _: *mut c_void) -> u32 {
    match code {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => STOP.notify_one(),
        SERVICE_CONTROL_INTERROGATE => {}
        _ => return ERROR_CALL_NOT_IMPLEMENTED,
    }
    0
}

fn report(handle: SERVICE_STATUS_HANDLE, state: u32, failure: u32) -> Result<()> {
    let mut status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        ..Default::default()
    };
    match state {
        SERVICE_RUNNING => {
            status.dwControlsAccepted = SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN
        }
        SERVICE_START_PENDING | SERVICE_STOP_PENDING => {
            status.dwCheckPoint = 1;
            status.dwWaitHint = 30_000;
        }
        SERVICE_STOPPED if failure != 0 => {
            status.dwWin32ExitCode = ERROR_SERVICE_SPECIFIC_ERROR;
            status.dwServiceSpecificExitCode = failure;
        }
        _ => {}
    }
    // SAFETY: the SCM handle belongs to this callback, which reports STOPPED once.
    if unsafe { SetServiceStatus(handle, &status) } == 0 {
        return Err(Error::last_os_error());
    }
    Ok(())
}

fn serve(handle: SERVICE_STATUS_HANDLE) -> std::result::Result<(), u32> {
    report(handle, SERVICE_START_PENDING, 0).map_err(|_| 1u32)?;
    let path = std::env::current_exe()
        .map_err(|_| 2u32)?
        .with_file_name("node.json");
    let node = load_node(path.to_str().ok_or(2u32)?).map_err(|_| 2u32)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| 3u32)?;
    runtime.block_on(async {
        let tun = create_tun(&node).map_err(|_| 4u32)?;
        let work = panel::run_with_ready(node, tun, false, || report(handle, SERVICE_RUNNING, 0));
        tokio::select! {
            result = work => result.map_err(|_| 5u32),
            _ = STOP.notified() => report(handle, SERVICE_STOP_PENDING, 0).map_err(|_| 1u32),
        }
    })
}

unsafe extern "system" fn service_main(_: u32, _: *mut *mut u16) {
    // SAFETY: no borrowed state crosses the callback boundary.
    let handle = unsafe { RegisterServiceCtrlHandlerExW(NAME, Some(control), ptr::null()) };
    if handle.is_null() {
        return;
    }
    let failure = match std::panic::catch_unwind(|| serve(handle)) {
        Ok(Ok(())) => 0,
        Ok(Err(code)) => code,
        Err(_) => 6,
    };
    let _ = report(handle, SERVICE_STOPPED, failure);
}
