use crate::platform::wide;
use std::{collections::BTreeMap, path::PathBuf, ptr};
use windows_sys::Win32::{
    Foundation::*,
    Graphics::Gdi::*,
    System::{Com::*, Threading::*},
    UI::{Shell::*, WindowsAndMessaging::*},
};

pub fn process(window: HWND) -> Option<String> {
    unsafe {
        let mut id = 0;
        GetWindowThreadProcessId(window, &mut id);
        let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, id);
        if h.is_null() {
            return None;
        }
        let mut path = [0u16; 4096];
        let mut n = 4096;
        let ok = QueryFullProcessImageNameW(h, 0, path.as_mut_ptr(), &mut n);
        CloseHandle(h);
        (ok != 0).then(|| String::from_utf16_lossy(&path[..n as usize]))
    }
}
pub fn apps() -> serde_json::Value {
    unsafe extern "system" fn add(window: HWND, arg: LPARAM) -> i32 {
        unsafe {
            if IsWindowVisible(window) != 0
                && GetWindowTextLengthW(window) > 0
                && let Some(path) = process(window)
            {
                let out = &mut *(arg as *mut BTreeMap<String, String>);
                out.entry(path.to_lowercase()).or_insert(path);
            }
        }
        1
    }
    let mut out = BTreeMap::<String, String>::new();
    unsafe {
        EnumWindows(Some(add), &mut out as *mut _ as isize);
    }
    serde_json::Value::Array(out.values().map(|p|serde_json::json!({"bundleId":p,"name":std::path::Path::new(p).file_stem().unwrap_or_default()})).collect())
}
pub fn choose() -> Option<PathBuf> {
    unsafe {
        if CoInitializeEx(ptr::null(), COINIT_APARTMENTTHREADED as u32) < 0 {
            return None;
        }
        let mut name = [0u16; 260];
        let info = BROWSEINFOW {
            ulFlags: BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE,
            pszDisplayName: name.as_mut_ptr(),
            lpszTitle: windows_sys::w!("KeyArc · rules.json / gestures.json"),
            ..Default::default()
        };
        let item = SHBrowseForFolderW(&info);
        let mut buf = [0u16; 260];
        let result =
            (!item.is_null() && SHGetPathFromIDListW(item, buf.as_mut_ptr()) != 0).then(|| {
                PathBuf::from(String::from_utf16_lossy(
                    &buf[..buf.iter().position(|c| *c == 0).unwrap_or(260)],
                ))
            });
        CoTaskMemFree(item.cast());
        CoUninitialize();
        result
    }
}

#[derive(Default)]
pub struct Overlay {
    window: HWND,
    shown: Option<std::time::Instant>,
}
impl Overlay {
    pub fn hide(&mut self) {
        if self.shown.take().is_some() {
            unsafe {
                ShowWindow(self.window, SW_HIDE);
            }
        }
    }
    pub fn expire(&mut self) {
        if self.shown.is_some_and(|at| at.elapsed().as_millis() > 300) {
            self.hide()
        }
    }
    pub fn paint(&mut self, points: &[(i32, i32)], text: &str, edge: Option<(u8, f32)>, dpi: u32) {
        let Some(&(x, y)) = points.last() else {
            return self.hide();
        };
        if self.shown.is_some_and(|at| at.elapsed().as_millis() < 16) {
            return;
        }
        unsafe {
            if self.window.is_null() {
                self.window = CreateWindowExW(
                    WS_EX_TOPMOST
                        | WS_EX_NOACTIVATE
                        | WS_EX_LAYERED
                        | WS_EX_TRANSPARENT
                        | WS_EX_TOOLWINDOW,
                    windows_sys::w!("STATIC"),
                    ptr::null(),
                    WS_POPUP,
                    0,
                    0,
                    0,
                    0,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null(),
                );
                if self.window.is_null() {
                    return;
                }
            }
            let unit = |v: i32| v * dpi.clamp(96, 384) as i32 / 96;
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if GetMonitorInfoW(
                MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST),
                &mut info,
            ) == 0
            {
                return self.hide();
            }
            let r = info.rcMonitor;
            let w = unit(182).min(r.right - r.left);
            let h = unit(32).min(r.bottom - r.top);
            let left = (x - w / 2).clamp(
                r.left + unit(10),
                (r.right - w - unit(10)).max(r.left + unit(10)),
            );
            let top = (y + unit(18)).clamp(r.top, (r.bottom - h - unit(10)).max(r.top));
            let (mut l, mut t, mut right, mut bottom) = (left, top, left + w, top + h);
            for &(a, b) in points {
                l = l.min(a);
                t = t.min(b);
                right = right.max(a);
                bottom = bottom.max(b)
            }
            let pad = unit(64);
            let origin = POINT {
                x: l - pad,
                y: t - pad,
            };
            let size = SIZE {
                cx: right - l + 2 * pad,
                cy: bottom - t + 2 * pad,
            };
            let len = size.cx as usize * size.cy as usize;
            if len > 16_000_000 {
                return self.hide();
            }
            let dc = CreateCompatibleDC(ptr::null_mut());
            if dc.is_null() {
                return;
            }
            let header = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: size.cx,
                    biHeight: -size.cy,
                    biPlanes: 1,
                    biBitCount: 32,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut bits = ptr::null_mut();
            let bitmap =
                CreateDIBSection(dc, &header, DIB_RGB_COLORS, &mut bits, ptr::null_mut(), 0);
            if bitmap.is_null() {
                DeleteDC(dc);
                return;
            }
            let old = SelectObject(dc, bitmap);
            let pixels = std::slice::from_raw_parts_mut(bits.cast::<u32>(), len);
            pixels.fill(0);
            SetViewportOrgEx(dc, -origin.x, -origin.y, ptr::null_mut());
            let mut animate = 0i32;
            if edge.is_some() {
                SystemParametersInfoW(
                    SPI_GETCLIENTAREAANIMATION,
                    0,
                    (&mut animate as *mut i32).cast(),
                    0,
                );
            }
            for (width, color) in [(8, 0x653614), (4, 0xffaa42)] {
                let pen = CreatePen(PS_SOLID, unit(width), color);
                let previous = SelectObject(dc, pen);
                if let Some((side, progress)) = edge {
                    let half = unit(if animate == 0 {
                        36
                    } else {
                        16 + (36. * progress) as i32
                    });
                    let (dx, dy) = if side < 2 { (0, half) } else { (half, 0) };
                    MoveToEx(dc, x - dx, y - dy, ptr::null_mut());
                    LineTo(dc, x + dx, y + dy);
                } else {
                    MoveToEx(dc, points[0].0, points[0].1, ptr::null_mut());
                    for &(a, b) in points {
                        LineTo(dc, a, b);
                    }
                }
                SelectObject(dc, previous);
                DeleteObject(pen);
            }
            if !text.is_empty() {
                let brush = CreateSolidBrush(0x382b22);
                let prev = SelectObject(dc, brush);
                RoundRect(dc, left, top, left + w, top + h, h, h);
                SelectObject(dc, prev);
                DeleteObject(brush);
                let font = CreateFontW(
                    -unit(15),
                    0,
                    0,
                    0,
                    500,
                    0,
                    0,
                    0,
                    1,
                    0,
                    0,
                    4,
                    0,
                    windows_sys::w!("Segoe UI"),
                );
                let prev = SelectObject(dc, font);
                SetBkMode(dc, TRANSPARENT as i32);
                SetTextColor(dc, 0xffffff);
                let mut rect = RECT {
                    left: left + unit(8),
                    top,
                    right: left + w - unit(8),
                    bottom: top + h,
                };
                DrawTextW(
                    dc,
                    wide(text).as_ptr(),
                    -1,
                    &mut rect,
                    DT_CENTER | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX,
                );
                SelectObject(dc, prev);
                DeleteObject(font);
            }
            GdiFlush();
            // Black is the transparent background. Convert GDI RGB to premultiplied BGRA.
            for p in pixels {
                if *p != 0 {
                    *p = if *p == 0x143665 {
                        0x60201408
                    } else {
                        *p | 0xff000000
                    }
                }
            }
            let blend = BLENDFUNCTION {
                BlendOp: AC_SRC_OVER as u8,
                BlendFlags: 0,
                SourceConstantAlpha: 234,
                AlphaFormat: AC_SRC_ALPHA as u8,
            };
            SetViewportOrgEx(dc, 0, 0, ptr::null_mut());
            if UpdateLayeredWindow(
                self.window,
                ptr::null_mut(),
                &origin,
                &size,
                dc,
                &POINT::default(),
                0,
                &blend,
                ULW_ALPHA,
            ) != 0
            {
                ShowWindow(self.window, SW_SHOWNOACTIVATE);
                self.shown = Some(std::time::Instant::now());
            } else {
                self.hide()
            }
            SelectObject(dc, old);
            DeleteObject(bitmap);
            DeleteDC(dc);
        }
    }
}
impl Drop for Overlay {
    fn drop(&mut self) {
        if !self.window.is_null() {
            unsafe {
                DestroyWindow(self.window);
            }
        }
    }
}
