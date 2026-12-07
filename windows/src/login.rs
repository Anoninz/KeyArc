use crate::platform::wide;
use keyarc_windows::ui::login_command;
use std::{io, path::Path, ptr};
use windows_sys::Win32::{Foundation::*, System::Registry::*};

const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";

pub fn set(enabled: bool) -> io::Result<()> {
    let name = wide("KeyArc");
    let path = wide(RUN);
    if !enabled {
        let status = unsafe { RegDeleteKeyValueW(HKEY_CURRENT_USER, path.as_ptr(), name.as_ptr()) };
        return match status {
            ERROR_SUCCESS | ERROR_FILE_NOT_FOUND => Ok(()),
            error => Err(io::Error::from_raw_os_error(error as i32)),
        };
    }
    let exe = std::env::current_exe()?.canonicalize()?;
    let command = exe
        .to_str()
        .and_then(login_command)
        .ok_or_else(|| io::Error::other("The executable path cannot be registered for login"))?;
    let data = wide(&command);
    let status = unsafe {
        RegSetKeyValueW(
            HKEY_CURRENT_USER,
            path.as_ptr(),
            name.as_ptr(),
            REG_SZ,
            data.as_ptr().cast(),
            (data.len() * 2) as u32,
        )
    };
    if status != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    Ok(())
}

pub fn status() -> (&'static str, bool) {
    let mut bytes = [0u16; 261];
    let mut size = size_of_val(&bytes) as u32;
    let status = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            wide(RUN).as_ptr(),
            windows_sys::w!("KeyArc"),
            RRF_RT_REG_SZ,
            ptr::null_mut(),
            bytes.as_mut_ptr().cast(),
            &mut size,
        )
    };
    if status == ERROR_FILE_NOT_FOUND {
        return ("disabled", false);
    }
    if status != ERROR_SUCCESS {
        return ("unreadable", false);
    }
    let end = bytes.iter().position(|c| *c == 0).unwrap_or(bytes.len());
    let command = String::from_utf16_lossy(&bytes[..end]);
    let target = command
        .strip_prefix('"')
        .and_then(|value| value.strip_suffix("\" --background"));
    let exe = std::env::current_exe()
        .and_then(|path| path.canonicalize())
        .ok();
    let expected = exe
        .as_deref()
        .and_then(Path::to_str)
        .and_then(login_command);
    if expected.as_deref() == Some(command.as_str()) {
        ("enabled", true)
    } else if target.is_some_and(|target| Path::new(target).is_file()) {
        ("differentExecutable", true)
    } else {
        ("invalidPath", true)
    }
}

pub fn write_language(value: &str) -> io::Result<()> {
    let mut key = ptr::null_mut();
    let code = unsafe {
        RegCreateKeyExW(
            HKEY_CURRENT_USER,
            windows_sys::w!("Software\\KeyArc"),
            0,
            ptr::null(),
            REG_OPTION_NON_VOLATILE,
            KEY_SET_VALUE,
            ptr::null(),
            &mut key,
            ptr::null_mut(),
        )
    };
    if code != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(code as i32));
    }
    let data = wide(value);
    let code = unsafe {
        let code = RegSetValueExW(
            key,
            windows_sys::w!("Language"),
            0,
            REG_SZ,
            data.as_ptr().cast(),
            (data.len() * 2) as u32,
        );
        RegCloseKey(key);
        code
    };
    if code != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(code as i32));
    }
    Ok(())
}
