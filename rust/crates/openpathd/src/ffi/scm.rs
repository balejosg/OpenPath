//! Service control manager: dispatcher, status reporting and registration.

use super::wide;
use std::ffi::c_void;
use std::io;
use std::path::Path;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::OnceLock;
use windows_sys::Win32::Foundation::{ERROR_CALL_NOT_IMPLEMENTED, NO_ERROR};
use windows_sys::Win32::System::Services::{
    ChangeServiceConfig2W, CloseServiceHandle, ControlService, CreateServiceW, DeleteService,
    OpenSCManagerW, OpenServiceW, RegisterServiceCtrlHandlerExW, SetServiceStatus,
    StartServiceCtrlDispatcherW, SC_ACTION, SC_ACTION_RESTART, SC_HANDLE, SC_MANAGER_ALL_ACCESS,
    SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP, SERVICE_ALL_ACCESS,
    SERVICE_CONFIG_FAILURE_ACTIONS, SERVICE_CONFIG_FAILURE_ACTIONS_FLAG, SERVICE_CONTROL_SHUTDOWN,
    SERVICE_CONTROL_STOP, SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL, SERVICE_FAILURE_ACTIONSW,
    SERVICE_FAILURE_ACTIONS_FLAG, SERVICE_RUNNING, SERVICE_START_PENDING, SERVICE_STATUS,
    SERVICE_STOPPED, SERVICE_STOP_PENDING, SERVICE_TABLE_ENTRYW, SERVICE_WIN32_OWN_PROCESS,
};

pub const SERVICE_NAME: &str = "OpenPathAgentSvc";

/// The service body: call `ready` once serving, return when `stop` resolves.
/// An `Err` is reported as a failed service so the SCM restarts it.
pub type ServiceBody = Box<
    dyn FnOnce(tokio::sync::oneshot::Receiver<()>, &dyn Fn()) -> Result<(), String> + Send + Sync,
>;

static BODY: OnceLock<std::sync::Mutex<Option<ServiceBody>>> = OnceLock::new();
static STOP: std::sync::Mutex<Option<tokio::sync::oneshot::Sender<()>>> =
    std::sync::Mutex::new(None);
static STATUS_HANDLE: AtomicIsize = AtomicIsize::new(0);

/// Hands the process to the SCM. Returns when the service has stopped; fails
/// when the process was not started as a service.
pub fn run(body: ServiceBody) -> io::Result<()> {
    BODY.get_or_init(|| std::sync::Mutex::new(Some(body)));
    let mut name = wide(SERVICE_NAME.as_ref());
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: name.as_mut_ptr(),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW {
            lpServiceName: std::ptr::null_mut(),
            lpServiceProc: None,
        },
    ];
    // SAFETY: the table is terminated by a null entry and, like `name`, lives
    // until the dispatcher returns.
    if unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn report(state: u32, exit_code: u32) {
    let handle = STATUS_HANDLE.load(Ordering::SeqCst);
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        dwControlsAccepted: if state == SERVICE_RUNNING {
            SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN
        } else {
            0
        },
        dwWin32ExitCode: exit_code,
        dwServiceSpecificExitCode: 0,
        dwCheckPoint: 0,
        dwWaitHint: if state == SERVICE_START_PENDING || state == SERVICE_STOP_PENDING {
            10_000
        } else {
            0
        },
    };
    // SAFETY: `handle` came from RegisterServiceCtrlHandlerExW and `status` is
    // fully initialized.
    unsafe {
        SetServiceStatus(handle as *mut c_void, &status);
    }
}

unsafe extern "system" fn handler(
    control: u32,
    _event_type: u32,
    _event_data: *mut c_void,
    _context: *mut c_void,
) -> u32 {
    match control {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => {
            report(SERVICE_STOP_PENDING, NO_ERROR);
            if let Some(stop) = STOP.lock().ok().and_then(|mut slot| slot.take()) {
                let _ = stop.send(());
            }
            NO_ERROR
        }
        // SERVICE_CONTROL_INTERROGATE
        4 => NO_ERROR,
        _ => ERROR_CALL_NOT_IMPLEMENTED,
    }
}

unsafe extern "system" fn service_main(_argc: u32, _argv: *mut *mut u16) {
    let name = wide(SERVICE_NAME.as_ref());
    // SAFETY: `name` is NUL-terminated and `handler` matches the signature.
    let handle = unsafe {
        RegisterServiceCtrlHandlerExW(name.as_ptr(), Some(handler), std::ptr::null_mut())
    };
    if handle.is_null() {
        return;
    }
    STATUS_HANDLE.store(handle as isize, Ordering::SeqCst);
    report(SERVICE_START_PENDING, NO_ERROR);
    let (stop, stopped) = tokio::sync::oneshot::channel();
    if let Ok(mut slot) = STOP.lock() {
        *slot = Some(stop);
    }
    let body = BODY.get().and_then(|body| body.lock().ok()?.take());
    let outcome = match body {
        Some(body) => body(stopped, &|| report(SERVICE_RUNNING, NO_ERROR)),
        None => Err("no service body".to_string()),
    };
    // 1067 = ERROR_PROCESS_ABORTED; with the non-crash failure flag set it
    // triggers the recovery actions.
    report(
        SERVICE_STOPPED,
        if outcome.is_ok() { NO_ERROR } else { 1067 },
    );
}

struct Handle(SC_HANDLE);

impl Handle {
    fn new(handle: SC_HANDLE) -> io::Result<Self> {
        if handle.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(handle))
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: the handle is open and closed exactly once.
        unsafe {
            CloseServiceHandle(self.0);
        }
    }
}

fn manager() -> io::Result<Handle> {
    // SAFETY: null machine and database names select the local active SCM.
    Handle::new(unsafe {
        OpenSCManagerW(std::ptr::null(), std::ptr::null(), SC_MANAGER_ALL_ACCESS)
    })
}

/// Registers the service as LocalSystem with manual start; the engine switch
/// decides when it becomes automatic.
pub fn install(executable: &Path, root: &Path) -> io::Result<()> {
    let manager = manager()?;
    let name = wide(SERVICE_NAME.as_ref());
    let display = wide("OpenPath Agent Service".as_ref());
    let command = wide(
        format!(
            "\"{}\" --service --root \"{}\"",
            executable.display(),
            root.display()
        )
        .as_ref(),
    );
    // SAFETY: all strings are NUL-terminated and outlive the call; the null
    // arguments select no load group, no dependencies and LocalSystem.
    let service = Handle::new(unsafe {
        CreateServiceW(
            manager.0,
            name.as_ptr(),
            display.as_ptr(),
            SERVICE_ALL_ACCESS,
            SERVICE_WIN32_OWN_PROCESS,
            SERVICE_DEMAND_START,
            SERVICE_ERROR_NORMAL,
            command.as_ptr(),
            std::ptr::null(),
            std::ptr::null_mut(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
        )
    })?;
    set_recovery(&service)
}

/// Restart after 1, 2 and 5 seconds, also when the service stops with an error.
fn set_recovery(service: &Handle) -> io::Result<()> {
    let mut actions = [1000u32, 2000, 5000].map(|delay| SC_ACTION {
        Type: SC_ACTION_RESTART,
        Delay: delay,
    });
    let mut failure = SERVICE_FAILURE_ACTIONSW {
        dwResetPeriod: 86_400,
        lpRebootMsg: std::ptr::null_mut(),
        lpCommand: std::ptr::null_mut(),
        cActions: actions.len() as u32,
        lpsaActions: actions.as_mut_ptr(),
    };
    let mut flag = SERVICE_FAILURE_ACTIONS_FLAG {
        fFailureActionsOnNonCrashFailures: 1,
    };
    // SAFETY: each call receives the structure that matches its info level,
    // valid (with `actions`) for the duration of the call.
    let configured = unsafe {
        ChangeServiceConfig2W(
            service.0,
            SERVICE_CONFIG_FAILURE_ACTIONS,
            std::ptr::from_mut(&mut failure).cast(),
        ) != 0
            && ChangeServiceConfig2W(
                service.0,
                SERVICE_CONFIG_FAILURE_ACTIONS_FLAG,
                std::ptr::from_mut(&mut flag).cast(),
            ) != 0
    };
    if !configured {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Asks the service to stop and marks it for deletion.
pub fn uninstall() -> io::Result<()> {
    let manager = manager()?;
    let name = wide(SERVICE_NAME.as_ref());
    // SAFETY: `name` is NUL-terminated and `manager` is open.
    let service =
        Handle::new(unsafe { OpenServiceW(manager.0, name.as_ptr(), SERVICE_ALL_ACCESS) })?;
    // SAFETY: SERVICE_STATUS is plain data, so zero is a valid value.
    let mut status: SERVICE_STATUS = unsafe { std::mem::zeroed() };
    // SAFETY: `service` is open and `status` is valid for writes. A service
    // that is not running makes the stop fail, which is fine.
    unsafe {
        ControlService(service.0, SERVICE_CONTROL_STOP, &mut status);
    }
    // SAFETY: `service` is open with DELETE access.
    if unsafe { DeleteService(service.0) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
