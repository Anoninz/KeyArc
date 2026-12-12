use crate::platform::{Handle, wide};
use keyarc_windows::ipc::{Args, LIMIT, Request, line};
use serde_json::{Value, json};
use std::{
    io, ptr,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{Receiver, SyncSender, TryRecvError, sync_channel},
    },
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::*,
    Security::{
        Authorization::{
            ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
            SDDL_REVISION_1,
        },
        *,
    },
    Storage::FileSystem::*,
    System::{Console::*, Pipes::*, Threading::*},
};

// Synchronous CreateFileW opens can request attribute reads even with zero
// explicit data access. Never grant GENERIC_WRITE: FILE_APPEND_DATA aliases
// FILE_CREATE_PIPE_INSTANCE on a named pipe.
const CLIENT_ACCESS: u32 = SYNCHRONIZE | FILE_READ_ATTRIBUTES | FILE_READ_DATA | FILE_WRITE_DATA;
const _: () = assert!(CLIENT_ACCESS & FILE_CREATE_PIPE_INSTANCE == 0);

#[derive(PartialEq, Eq)]
pub struct Principal {
    user: String,
    pub logon: String,
    session: u32,
}

fn sid_string(sid: PSID) -> io::Result<String> {
    let mut value = ptr::null_mut();
    if unsafe { ConvertSidToStringSidW(sid, &mut value) } == 0 {
        return Err(io::Error::last_os_error());
    }
    unsafe {
        let len = (0..).take_while(|i| *value.add(*i) != 0).count();
        let sid = String::from_utf16_lossy(std::slice::from_raw_parts(value, len));
        LocalFree(value.cast());
        Ok(sid)
    }
}

fn token_info(token: HANDLE, class: TOKEN_INFORMATION_CLASS) -> io::Result<Vec<usize>> {
    let mut bytes = 0;
    unsafe {
        GetTokenInformation(token, class, ptr::null_mut(), 0, &mut bytes);
    }
    if bytes == 0 || bytes > 65_536 {
        return Err(io::Error::last_os_error());
    }
    let mut data = vec![0usize; (bytes as usize).div_ceil(size_of::<usize>())];
    if unsafe { GetTokenInformation(token, class, data.as_mut_ptr().cast(), bytes, &mut bytes) }
        == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(data)
}

impl Principal {
    fn token(token: HANDLE) -> io::Result<Self> {
        let user = token_info(token, TokenUser)?;
        let logon = token_info(token, TokenLogonSid)?;
        let session = token_info(token, TokenSessionId)?;
        if user.len() * size_of::<usize>() < size_of::<TOKEN_USER>()
            || logon.len() * size_of::<usize>() < size_of::<TOKEN_GROUPS>()
        {
            return Err(io::Error::other("Unexpected token layout"));
        }
        let user = unsafe { &*user.as_ptr().cast::<TOKEN_USER>() };
        let logon = unsafe { &*logon.as_ptr().cast::<TOKEN_GROUPS>() };
        if logon.GroupCount != 1 {
            return Err(io::Error::other("No interactive logon SID"));
        }
        Ok(Self {
            user: sid_string(user.User.Sid)?,
            logon: sid_string(logon.Groups[0].Sid)?,
            session: session[0] as u32,
        })
    }

    fn process(process: HANDLE) -> io::Result<Self> {
        let mut token = ptr::null_mut();
        if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let token = Handle(token);
        Self::token(token.0)
    }

    pub fn current() -> io::Result<Self> {
        Self::process(unsafe { GetCurrentProcess() })
    }

    fn pipe_name(&self) -> Vec<u16> {
        let name = format!(r"\\.\pipe\KeyArc.{}", self.logon);
        // Never connect a native test to the user's running GUI.
        #[cfg(test)]
        let name = format!("{name}.test.{}", std::process::id());
        wide(&name)
    }

    fn verify_server(&self, pipe: HANDLE) -> bool {
        let mut pid = 0;
        if unsafe { GetNamedPipeServerProcessId(pipe, &mut pid) } == 0 {
            return false;
        }
        let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if process.is_null() {
            return false;
        }
        let process = Handle(process);
        Self::process(process.0).is_ok_and(|principal| principal == *self)
    }

    fn verify_client(&self, pipe: HANDLE) -> bool {
        if unsafe { ImpersonateNamedPipeClient(pipe) } == 0 {
            return false;
        }
        let mut token = ptr::null_mut();
        let ok = unsafe { OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, 1, &mut token) } != 0;
        if unsafe { RevertToSelf() } == 0 {
            std::process::abort();
        }
        if !ok {
            return false;
        }
        let token = Handle(token);
        Self::token(token.0).is_ok_and(|principal| principal == *self)
    }
}

pub struct Job {
    pub request: Request,
    pub deadline: Instant,
    pub live: Arc<AtomicBool>,
    pub reply: SyncSender<Value>,
}

pub struct Server {
    pub requests: Receiver<Job>,
    stop: Arc<AtomicBool>,
}

impl Server {
    pub fn start(principal: Principal) -> io::Result<Self> {
        let (jobs, requests) = sync_channel(4);
        let (startup, ready) = sync_channel(1);
        let stop = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&stop);
        thread::Builder::new()
            .name("KeyArc control pipe".into())
            .spawn(move || {
                let pipe = create(&principal);
                match pipe {
                    Ok(pipe) => {
                        if startup.send(Ok(())).is_err() {
                            return;
                        }
                        serve(pipe, &principal, &jobs, &flag);
                    }
                    Err(error) => {
                        let _ = startup.send(Err(error));
                    }
                }
            })?;
        ready.recv().map_err(io::Error::other)??;
        Ok(Self { requests, stop })
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
    }
}

fn create(principal: &Principal) -> io::Result<Handle> {
    let mut descriptor = ptr::null_mut();
    let sddl = wide(&format!(
        "D:P(A;;0x{CLIENT_ACCESS:08x};;;{})",
        principal.logon
    ));
    if unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor,
            ptr::null_mut(),
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    let security = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: descriptor.cast(),
        bInheritHandle: 0,
    };
    let pipe = unsafe {
        let pipe = CreateNamedPipeW(
            principal.pipe_name().as_ptr(),
            PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_NOWAIT | PIPE_REJECT_REMOTE_CLIENTS,
            1,
            LIMIT as u32,
            LIMIT as u32,
            0,
            &security,
        );
        let error = io::Error::last_os_error();
        LocalFree(descriptor.cast());
        if pipe == INVALID_HANDLE_VALUE {
            return Err(error);
        }
        Handle(pipe)
    };
    Ok(pipe)
}

fn serve(pipe: Handle, principal: &Principal, jobs: &SyncSender<Job>, stop: &AtomicBool) {
    while !stop.load(Ordering::Acquire) {
        let connected = unsafe { ConnectNamedPipe(pipe.0, ptr::null_mut()) } != 0;
        if !connected {
            match unsafe { GetLastError() } {
                ERROR_PIPE_CONNECTED => {}
                ERROR_PIPE_LISTENING => {
                    thread::sleep(Duration::from_millis(10));
                    continue;
                }
                ERROR_NO_DATA => {
                    unsafe {
                        DisconnectNamedPipe(pipe.0);
                    }
                    continue;
                }
                _ => return,
            }
        }
        if let Some(bytes) = read_line(pipe.0, Instant::now() + Duration::from_millis(500))
            && principal.verify_client(pipe.0)
            && let Ok(request) = Request::parse(&bytes)
        {
            let deadline = Instant::now()
                + if request.cmd == "pair" {
                    Duration::from_millis(64_800)
                } else if request.cmd == "switch" {
                    Duration::from_millis(3350)
                } else {
                    Duration::from_millis(1_950)
                };
            let response = match request.validate() {
                Ok(()) => dispatch(pipe.0, jobs, stop, &request, deadline),
                Err(code) => Some(request.response(code, json!({}))),
            };
            if let Some(mut response) = response {
                let encoded = line(&response).unwrap_or_else(|| {
                    response = request.response(1, json!({}));
                    line(&response).unwrap_or_default()
                });
                if write(pipe.0, &encoded) {
                    let drain = Instant::now() + Duration::from_millis(250);
                    while !stop.load(Ordering::Acquire)
                        && Instant::now() < drain
                        && available(pipe.0).is_some()
                    {
                        thread::sleep(Duration::from_millis(5));
                    }
                }
            }
        }
        unsafe {
            DisconnectNamedPipe(pipe.0);
        }
    }
}

fn dispatch(
    pipe: HANDLE,
    jobs: &SyncSender<Job>,
    stop: &AtomicBool,
    request: &Request,
    deadline: Instant,
) -> Option<Value> {
    let (reply, response) = sync_channel(1);
    let live = Arc::new(AtomicBool::new(true));
    if jobs
        .try_send(Job {
            request: request.clone(),
            deadline,
            live: Arc::clone(&live),
            reply,
        })
        .is_err()
    {
        return Some(request.response(5, json!({})));
    }
    let result = loop {
        if stop.load(Ordering::Acquire) || available(pipe) != Some(0) {
            break None;
        }
        match response.try_recv() {
            Ok(value) => break Some(value),
            Err(TryRecvError::Disconnected) => break Some(request.response(3, json!({}))),
            Err(TryRecvError::Empty) => {}
        }
        if Instant::now() >= deadline {
            break Some(request.response(6, json!({})));
        }
        thread::sleep(Duration::from_millis(5));
    };
    live.store(false, Ordering::Release);
    result
}

fn available(pipe: HANDLE) -> Option<u32> {
    let mut bytes = 0;
    (unsafe {
        PeekNamedPipe(
            pipe,
            ptr::null_mut(),
            0,
            ptr::null_mut(),
            &mut bytes,
            ptr::null_mut(),
        )
    } != 0)
        .then_some(bytes)
}

fn read_line(pipe: HANDLE, deadline: Instant) -> Option<Vec<u8>> {
    let mut data = Vec::new();
    let mut buffer = [0u8; 4096];
    while data.len() < LIMIT && Instant::now() < deadline {
        let ready = available(pipe)? as usize;
        if ready == 0 {
            thread::sleep(Duration::from_millis(5));
            continue;
        }
        let count = ready.min(buffer.len()).min(LIMIT - data.len());
        let mut read = 0;
        if unsafe {
            ReadFile(
                pipe,
                buffer.as_mut_ptr(),
                count as u32,
                &mut read,
                ptr::null_mut(),
            )
        } == 0
            || read == 0
        {
            return None;
        }
        let bytes = &buffer[..read as usize];
        data.extend_from_slice(bytes);
        if bytes.contains(&b'\n') {
            return Some(data);
        }
    }
    None
}

fn write(handle: HANDLE, data: &[u8]) -> bool {
    let mut offset = 0;
    while offset < data.len() {
        let mut count = 0;
        if unsafe {
            WriteFile(
                handle,
                data[offset..].as_ptr(),
                (data.len() - offset) as u32,
                &mut count,
                ptr::null_mut(),
            )
        } == 0
            || count == 0
        {
            return false;
        }
        offset += count as usize;
    }
    true
}

fn connect(principal: &Principal) -> io::Result<Handle> {
    let name = principal.pipe_name();
    let deadline = Instant::now() + Duration::from_millis(500);
    loop {
        let pipe = unsafe {
            CreateFileW(
                name.as_ptr(),
                CLIENT_ACCESS,
                0,
                ptr::null(),
                OPEN_EXISTING,
                SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                ptr::null_mut(),
            )
        };
        if pipe != INVALID_HANDLE_VALUE {
            let pipe = Handle(pipe);
            return principal
                .verify_server(pipe.0)
                .then_some(pipe)
                .ok_or_else(|| {
                    io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "Pipe server identity mismatch",
                    )
                });
        }
        let error = io::Error::last_os_error();
        if !matches!(
            error.raw_os_error().map(|code| code as u32),
            Some(ERROR_PIPE_BUSY | ERROR_FILE_NOT_FOUND)
        ) || Instant::now() >= deadline
        {
            return Err(error);
        }
        thread::sleep(Duration::from_millis(25));
    }
}

fn exchange(request: &Request) -> Value {
    let pipe = match Principal::current().and_then(|principal| connect(&principal)) {
        Ok(pipe) => pipe,
        Err(error) => {
            let exit = match error.kind() {
                io::ErrorKind::PermissionDenied => 4,
                io::ErrorKind::NotFound => 3,
                _ if error.raw_os_error() == Some(ERROR_PIPE_BUSY as i32) => 6,
                _ => 1,
            };
            let mut response = request.response(exit, json!({}));
            if exit != 3 {
                response["error"]["message"] = json!(format!("Local IPC: {error}"));
                response["error"]["win32"] = json!(error.raw_os_error());
            }
            return response;
        }
    };
    let timeout = match request.cmd.as_str() {
        "pair" => Duration::from_secs(65),
        "switch" => Duration::from_millis(3500),
        _ => Duration::from_secs(2),
    };
    let deadline = Instant::now() + timeout;
    if !line(request).is_some_and(|bytes| write(pipe.0, &bytes)) {
        return request.response(6, json!({}));
    }
    match read_line(pipe.0, deadline).and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
    {
        Some(value) if value["v"] == 1 && value["id"] == request.id && value["ok"].is_boolean() => {
            value
        }
        Some(_) => request.response(8, json!({})),
        None => request.response(6, json!({})),
    }
}

pub fn cli(args: &[String]) -> i32 {
    let json = args.iter().any(|arg| arg == "--json");
    let args: Vec<_> = args.iter().filter(|arg| arg.as_str() != "--json").collect();
    let request = Request {
        v: 1,
        id: format!("{}-{:?}", std::process::id(), std::time::SystemTime::now()),
        cmd: args.first().map_or_else(String::new, |s| (*s).clone()),
        args: Args {
            target: args.get(1).map(|s| (*s).clone()),
        },
    };
    let response = if args.len() > 2 || request.validate().is_err() {
        request.response(2, json!({}))
    } else {
        exchange(&request)
    };
    let exit = if response["ok"] == true {
        0
    } else {
        response["error"]["exitCode"]
            .as_u64()
            .filter(|code| (1..=8).contains(code))
            .unwrap_or(8) as i32
    };
    let stream = if json || exit == 0 {
        STD_OUTPUT_HANDLE
    } else {
        STD_ERROR_HANDLE
    };
    let mut handle = unsafe { GetStdHandle(stream) };
    if handle.is_null() || handle == INVALID_HANDLE_VALUE {
        unsafe {
            AttachConsole(ATTACH_PARENT_PROCESS);
            handle = GetStdHandle(stream);
        }
    }
    if !handle.is_null() && handle != INVALID_HANDLE_VALUE {
        if json || exit == 0 {
            if let Some(bytes) = line(&response) {
                write(handle, &bytes);
            }
        } else if let Some(message) = response["error"]["message"].as_str() {
            write(handle, format!("{message}\n").as_bytes());
        }
    }
    exit
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_pipe_round_trips_status_and_doctor() {
        let mut server =
            Server::start(Principal::current().expect("server token")).expect("CreateNamedPipeW");
        let commands = ["status", "doctor", "status"];
        thread::scope(|scope| {
            let jobs = &mut server.requests;
            // Only the application handler is substituted. A Job can arrive
            // here only after reading the pipe and verifying the thread token.
            scope.spawn(move || {
                for cmd in commands {
                    let job = jobs
                        .recv_timeout(Duration::from_secs(5))
                        .expect("authenticated job");
                    assert_eq!(job.request.cmd, cmd);
                    assert!(job.live.load(Ordering::Acquire));
                    job.reply
                        .send(job.request.response(0, json!({"cmd":cmd,"name":"键芒"})))
                        .unwrap();
                }
            });
            for (i, cmd) in commands.into_iter().enumerate() {
                let request = Request {
                    v: 1,
                    id: format!("native-{i}"),
                    cmd: cmd.into(),
                    args: Args::default(),
                };
                assert_eq!(
                    exchange(&request),
                    request.response(0, json!({"cmd":cmd,"name":"键芒"}))
                );
            }
        });
    }
}
