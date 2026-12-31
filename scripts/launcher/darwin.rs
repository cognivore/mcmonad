// Darwin's libproc includes the process generation in an audit token. A pid
// alone could have been reused between checking the executable and signalling.
use std::ffi::{c_char, CString};
use std::io;
use std::mem::{size_of, size_of_val};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::Child;
use std::sync::atomic::{AtomicBool, Ordering};

pub const INT: i32 = 2;
pub const TERM: i32 = 15;
const PROC_UID_ONLY: u32 = 4;
const TASK_AUDIT_TOKEN: u32 = 15;
type AuditToken = [u32; 8];

unsafe extern "C" {
    fn getuid() -> u32;
    fn mach_absolute_time() -> u64;
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
    fn kill(pid: i32, sig: i32) -> i32;
    fn proc_listpidspath(
        kind: u32,
        uid: u32,
        path: *const c_char,
        flags: u32,
        pids: *mut i32,
        bytes: i32,
    ) -> i32;
    static mach_task_self_: u32;
    fn task_name_for_pid(task: u32, pid: i32, name: *mut u32) -> i32;
    fn task_info(name: u32, flavor: u32, token: *mut u32, words: *mut u32) -> i32;
    fn mach_port_deallocate(task: u32, name: u32) -> i32;
    fn proc_pidpath_audittoken(token: *mut AuditToken, path: *mut u8, bytes: u32) -> i32;
    fn proc_signal_with_audittoken(token: *mut AuditToken, sig: i32) -> i32;
}

pub fn uid() -> u32 {
    // SAFETY: getuid has no preconditions.
    unsafe { getuid() }
}

// If a Finder copy unlinks the core before its first observation, the
// new process can still notice the end of the supervisor that opened it.
pub fn supervision() -> String {
    // SAFETY: the monotonic clock has no preconditions. The kernel reports
    // process birth in the same units. This process already owns the pid.
    let stamp = unsafe { mach_absolute_time() };
    format!("MCMONAD_SUPERVISOR={}:{stamp}", std::process::id())
}

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn request_stop(_: i32) {
    STOP.store(true, Ordering::Relaxed);
}

pub fn stopping() -> bool {
    STOP.load(Ordering::Relaxed)
}

pub fn listen() -> io::Result<()> {
    for sig in [TERM, INT] {
        // SAFETY: request_stop only performs a lock-free atomic store.
        if unsafe { signal(sig, request_stop) } == usize::MAX {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

pub fn signal_child(child: &mut Child, sig: i32) -> io::Result<()> {
    if child.try_wait()?.is_none() {
        // SAFETY: this process owns the unreaped child. Its positive pid is
        // reserved until the next wait, even if it exits in the meantime.
        if unsafe { kill(child.id() as i32, sig) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

pub struct Core(AuditToken);

impl Core {
    pub fn stop(mut self) -> io::Result<()> {
        // SAFETY: the kernel checks this specific task generation.
        if unsafe { proc_signal_with_audittoken(&mut self.0, TERM) } != 0 {
            let err = io::Error::last_os_error();
            // ESRCH means this generation already exited.
            if err.raw_os_error() != Some(3) {
                return Err(err);
            }
        }
        Ok(())
    }
}

pub fn core_at(executable: &Path) -> io::Result<Option<Core>> {
    let path = executable.as_os_str().as_bytes();
    let path_c = CString::new(path)?;
    let mut pids = [0; 64];
    // SAFETY: the output capacity is in bytes.
    let count = unsafe {
        proc_listpidspath(
            PROC_UID_ONLY,
            uid(),
            path_c.as_ptr(),
            0,
            pids.as_mut_ptr(),
            size_of_val(&pids[..]) as i32,
        )
    };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }

    if count as usize >= size_of_val(&pids[..]) {
        return Err(io::Error::other(
            "Too many references to the sibling executable to identify one running copy",
        ));
    }
    let mut found = None;
    for &pid in pids.iter().take(count as usize / size_of::<i32>()) {
        let mut name = 0;
        let mut token = [0; 8];
        let mut words = token.len() as u32;
        let mut buf = [0u8; 4096]; // PROC_PIDPATHINFO_MAXSIZE

        // SAFETY: the name right is released after task_info. The token
        // length is in 32-bit words, the path buffer length in bytes.
        unsafe {
            if task_name_for_pid(mach_task_self_, pid, &mut name) != 0 {
                continue;
            }
            let status = task_info(name, TASK_AUDIT_TOKEN, token.as_mut_ptr(), &mut words);
            mach_port_deallocate(mach_task_self_, name);
            if status != 0 || words != token.len() as u32 {
                continue;
            }
            let n = proc_pidpath_audittoken(&mut token, buf.as_mut_ptr(), buf.len() as u32);
            if n <= 0 || buf.get(..n as usize) != Some(path) {
                continue;
            }
            if found.is_some() {
                return Err(io::Error::other(
                    "Multiple copies of this exact sibling executable are running. Refusing to choose one",
                ));
            }
            found = Some(Core(token));
        }
    }
    Ok(found)
}
