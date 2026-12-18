use crate::platform::wide;
use keyarc_windows::ui::TrayTarget;
use std::{
    mem::size_of,
    ptr,
    sync::atomic::{AtomicBool, AtomicU32, Ordering},
    thread,
};
use windows_sys::Win32::{
    Foundation::*,
    System::{
        DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData},
        Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock},
    },
    UI::{Shell::*, WindowsAndMessaging::*},
};

pub const MESSAGE: u32 = WM_APP + 3;
pub const SETTINGS: u32 = 301;
pub const TOGGLE: u32 = 302;
pub const RETURN: u32 = 303;
pub const COPY: u32 = 304;
pub const EXIT: u32 = 305;
const TARGET: u32 = 400;

fn image(size: i32) -> HICON {
    unsafe {
        LoadImageW(
            windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(ptr::null()),
            ptr::without_provenance(1),
            IMAGE_ICON,
            size,
            size,
            LR_SHARED,
        )
    }
}
pub fn set_icons(window: HWND) {
    unsafe {
        for (kind, metric) in [(ICON_BIG, SM_CXICON), (ICON_SMALL, SM_CXSMICON)] {
            SendMessageW(
                window,
                WM_SETICON,
                kind as usize,
                image(GetSystemMetrics(metric)) as isize,
            );
        }
    }
}
pub fn status(window: HWND, label: &str) {
    let mut data = icon(window);
    for (out, c) in data
        .szTip
        .iter_mut()
        .take(127)
        .zip(label.encode_utf16().chain([0]))
    {
        *out = c
    }
    unsafe {
        Shell_NotifyIconW(NIM_MODIFY, &data);
    }
}
fn icon(window: HWND) -> NOTIFYICONDATAW {
    let label = wide("KeyArc");
    let mut data = NOTIFYICONDATAW {
        cbSize: size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: window,
        uID: 1,
        uFlags: NIF_MESSAGE | NIF_TIP | NIF_ICON,
        uCallbackMessage: MESSAGE,
        hIcon: unsafe { image(GetSystemMetrics(SM_CXSMICON)) },
        ..Default::default()
    };
    data.szTip[..label.len()].copy_from_slice(&label);
    data
}

pub fn add(window: HWND) {
    unsafe {
        Shell_NotifyIconW(NIM_ADD, &icon(window));
    }
}

pub fn remove(window: HWND) {
    unsafe {
        Shell_NotifyIconW(NIM_DELETE, &icon(window));
    }
}

static MENU_OPEN: AtomicBool = AtomicBool::new(false);

pub fn show_menu(
    enabled: bool,
    action: Option<String>,
    chinese: bool,
    targets: Vec<TrayTarget>,
    selected_target: std::sync::mpsc::SyncSender<TrayTarget>,
    output: &'static AtomicU32,
) {
    if MENU_OPEN.swap(true, Ordering::AcqRel) {
        return;
    }
    let started = thread::Builder::new()
        .name("KeyArc tray menu".into())
        .spawn(move || {
            unsafe {
                // A separate owner lets the popup track without stalling Engine::tick.
                let owner = CreateWindowExW(
                    WS_EX_TOOLWINDOW,
                    windows_sys::w!("STATIC"),
                    windows_sys::w!("KeyArc"),
                    WS_POPUP,
                    0,
                    0,
                    1,
                    1,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                );
                if !owner.is_null() {
                    let selected = menu(owner, enabled, action.as_deref(), chinese, &targets);
                    DestroyWindow(owner);
                    if let Some(index) = selected.checked_sub(TARGET)
                        && let Some(target) = targets.get(index as usize)
                    {
                        let _ = selected_target.try_send(target.clone());
                    } else if selected != 0 {
                        output.store(selected, Ordering::Release);
                    }
                }
            }
            MENU_OPEN.store(false, Ordering::Release);
        });
    if started.is_err() {
        MENU_OPEN.store(false, Ordering::Release);
    }
}

fn menu(
    window: HWND,
    enabled: bool,
    action: Option<&str>,
    chinese: bool,
    targets: &[TrayTarget],
) -> u32 {
    let label = |zh: &'static str, en: &'static str| if chinese { zh } else { en };
    unsafe {
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return 0;
        }
        for (id, title, available) in [
            (
                TOGGLE,
                if enabled {
                    label("暂停共享", "Pause sharing")
                } else {
                    label("启用共享", "Enable sharing")
                },
                true,
            ),
            (SETTINGS, label("设置…", "Settings…"), true),
            (
                RETURN,
                action.unwrap_or(label("当前使用本机", "Status: local")),
                action.is_some(),
            ),
            (COPY, label("复制诊断信息", "Copy diagnostics"), true),
            (EXIT, label("退出", "Quit"), true),
        ] {
            if matches!(id, TOGGLE | RETURN | COPY) && !crate::platform::device_sharing() {
                continue;
            }
            AppendMenuW(
                menu,
                MF_STRING | if available { MF_ENABLED } else { MF_GRAYED },
                id as usize,
                wide(title).as_ptr(),
            );
            if id == RETURN {
                for (index, target) in targets.iter().enumerate() {
                    let title = format!("{}{}", label("切换到 ", "Switch to "), target.name);
                    AppendMenuW(
                        menu,
                        MF_STRING | MF_ENABLED,
                        TARGET as usize + index,
                        wide(&title).as_ptr(),
                    );
                }
            }
        }
        let mut point = POINT::default();
        let id = if GetCursorPos(&mut point) != 0 {
            SetForegroundWindow(window);
            TrackPopupMenu(
                menu,
                TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                point.x,
                point.y,
                0,
                window,
                ptr::null(),
            ) as u32
        } else {
            0
        };
        DestroyMenu(menu);
        PostMessageW(window, WM_NULL, 0, 0);
        id
    }
}

pub fn copy(window: HWND, content: &str) -> bool {
    let text = wide(content);
    unsafe {
        if OpenClipboard(window) == 0 {
            return false;
        }
        let data = GlobalAlloc(GMEM_MOVEABLE, text.len() * 2);
        let mut success = false;
        if !data.is_null() {
            let target = GlobalLock(data);
            if !target.is_null() {
                ptr::copy_nonoverlapping(text.as_ptr(), target.cast(), text.len());
                GlobalUnlock(data);
                if EmptyClipboard() != 0 {
                    success = !SetClipboardData(13, data).is_null(); // CF_UNICODETEXT
                }
            }
            if !success {
                GlobalFree(data);
            }
        }
        CloseClipboard();
        success
    }
}

pub fn open(window: HWND, target: &std::ffi::OsStr) {
    use std::os::windows::ffi::OsStrExt;
    let value: Vec<u16> = target.encode_wide().chain([0]).collect();
    unsafe {
        ShellExecuteW(
            window,
            windows_sys::w!("open"),
            value.as_ptr(),
            ptr::null(),
            ptr::null(),
            SW_SHOWNORMAL,
        );
    }
}
