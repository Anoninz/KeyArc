use keyarc_windows::ui::Request;
use serde_json::Value;
use std::{io, path::Path};

#[cfg(any(target_env = "msvc", feature = "webview2-check"))]
mod implementation {
    use super::*;
    use crate::platform::wide;
    use keyarc_windows::ui::{CloseStep, LayoutClose, MAX_MESSAGE, PAGE, asset, settings_bounds};
    use std::{
        cell::{Cell, RefCell},
        rc::{Rc, Weak},
        sync::mpsc::{Receiver, sync_channel},
        time::Instant,
    };
    use webview2_com::{Microsoft::Web::WebView2::Win32::*, *};
    use windows::{
        Win32::{
            Foundation::{E_FAIL, HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM},
            System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize, IStream},
            UI::{
                Shell::SHCreateMemStream,
                WindowsAndMessaging::{
                    CW_USEDEFAULT, CreateWindowExW, DefWindowProcW, DestroyWindow, GetClientRect,
                    GetForegroundWindow, IsWindow, IsWindowVisible, RegisterClassW, SW_RESTORE,
                    SetForegroundWindow, ShowWindow, WNDCLASSW, WS_OVERLAPPEDWINDOW,
                },
            },
        },
        core::{Error, HSTRING, Interface, PCWSTR, PWSTR, Result, w},
    };
    use windows_sys::Win32::{
        Foundation::{POINT, RECT as NativeRect},
        Graphics::Gdi::{
            GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint,
            MonitorFromRect, MonitorFromWindow,
        },
        UI::{
            HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI},
            Input::KeyboardAndMouse::EnableWindow,
            WindowsAndMessaging::{
                GetCursorPos, SIZE_MINIMIZED, SWP_NOACTIVATE, SWP_NOZORDER, SetWindowPos, WM_CLOSE,
                WM_DPICHANGED, WM_MOVE, WM_SIZE,
            },
        },
    };

    type BrowserState = RefCell<Option<Result<(ICoreWebView2Controller, ICoreWebView2)>>>;
    type Browser = Rc<BrowserState>;
    struct View {
        hwnd: HWND,
        browser: Weak<BrowserState>,
        navigation: Rc<Cell<Option<u64>>>,
        close: LayoutClose,
    }

    // One settings HWND per UI thread. Keep only a weak reference, and never
    // hold a RefCell borrow across a COM call that can dispatch more messages.
    thread_local! {
        static VIEW: RefCell<Option<View>> = const { RefCell::new(None) };
        static POSITIONING: Cell<bool> = const { Cell::new(false) };
    }

    fn placement(suggested: Option<NativeRect>, mut dpi: u32) -> Option<[i32; 4]> {
        unsafe {
            let mut point = POINT::default();
            let monitor = if let Some(rect) = &suggested {
                MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST)
            } else if GetCursorPos(&mut point) != 0 {
                MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST)
            } else {
                MonitorFromWindow(GetForegroundWindow().0, MONITOR_DEFAULTTONEAREST)
            };
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if GetMonitorInfoW(monitor, &mut info) == 0 {
                return None;
            }
            let mut y = 0;
            if dpi == 0 && GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut y) < 0 {
                dpi = 96;
            }
            let edges = |r: NativeRect| [r.left, r.top, r.right, r.bottom];
            Some(settings_bounds(
                edges(info.rcWork),
                dpi,
                suggested.map(edges),
            ))
        }
    }

    fn position(hwnd: HWND, [x, y, w, h]: [i32; 4]) {
        // SetWindowPos can synchronously announce a DPI change. The target
        // rectangle is already in that monitor’s physical pixels.
        POSITIONING.set(true);
        unsafe {
            SetWindowPos(
                hwnd.0,
                std::ptr::null_mut(),
                x,
                y,
                w,
                h,
                SWP_NOACTIVATE | SWP_NOZORDER,
            );
        }
        POSITIONING.set(false);
    }

    fn resize(hwnd: HWND, controller: &ICoreWebView2Controller) {
        let mut bounds = RECT::default();
        unsafe {
            if GetClientRect(hwnd, &mut bounds).is_ok() && bounds.right > 0 && bounds.bottom > 0 {
                let _ = controller.SetBounds(bounds);
            }
        }
    }

    pub struct Editor {
        window: HWND,
        browser: Browser,
        requests: Receiver<Request>,
        loaded_navigation: Rc<Cell<Option<u64>>>,
        opened_at: std::time::Instant,
        _apartment: Apartment,
    }

    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe { CoUninitialize() };
        }
    }

    unsafe extern "system" fn window_proc(
        hwnd: HWND,
        message: u32,
        wp: WPARAM,
        lp: LPARAM,
    ) -> LRESULT {
        // Defer only the interactive close. Leave the document visible so
        // requests, replies and revision-conflict retries continue to flow.
        if message == WM_CLOSE
            && VIEW.with_borrow_mut(|slot| {
                slot.as_mut().filter(|v| v.hwnd == hwnd).is_some_and(|v| {
                    v.close.request(
                        crate::platform::device_sharing(),
                        v.navigation.get(),
                        Instant::now(),
                    )
                })
            })
        {
            unsafe {
                EnableWindow(hwnd.0, 0);
            }
            return LRESULT(0);
        }
        if message == windows_sys::Win32::UI::WindowsAndMessaging::WM_DESTROY {
            return LRESULT(0);
        }
        if message == WM_DPICHANGED && lp.0 != 0 {
            if POSITIONING.get() {
                return LRESULT(0);
            }
            let rect = unsafe { *(lp.0 as *const NativeRect) };
            if let Some(bounds) = placement(Some(rect), wp.0 as u32 & 0xffff) {
                position(hwnd, bounds);
                return LRESULT(0);
            }
        }
        if (message == WM_MOVE || message == WM_SIZE && wp.0 != SIZE_MINIMIZED as usize)
            && let Some(browser) = VIEW.with_borrow(|view| {
                view.as_ref()
                    .filter(|v| v.hwnd == hwnd)
                    .and_then(|v| v.browser.upgrade())
            })
            && let Some(controller) = browser.try_borrow().ok().and_then(|b| {
                b.as_ref()?
                    .as_ref()
                    .ok()
                    .map(|(controller, _)| controller.clone())
            })
        {
            if message == WM_SIZE {
                resize(hwnd, &controller);
            } else {
                unsafe {
                    let _ = controller.NotifyParentWindowPositionChanged();
                }
            }
        }
        unsafe { DefWindowProcW(hwnd, message, wp, lp) }
    }

    impl Editor {
        pub fn open(directory: &Path) -> io::Result<Self> {
            Self::create(directory).map_err(io::Error::other)
        }

        fn create(directory: &Path) -> Result<Self> {
            unsafe {
                CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
                let apartment = Apartment;
                let class = w!("KeyArc.Settings");
                let instance = HINSTANCE(
                    windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(std::ptr::null()),
                );
                RegisterClassW(&WNDCLASSW {
                    hInstance: instance,
                    lpszClassName: class,
                    lpfnWndProc: Some(window_proc),
                    ..Default::default()
                });
                let [x, y, width, height] =
                    placement(None, 0).unwrap_or([CW_USEDEFAULT, CW_USEDEFAULT, 980, 700]);
                let window = CreateWindowExW(
                    Default::default(),
                    class,
                    w!("KeyArc"),
                    WS_OVERLAPPEDWINDOW,
                    x,
                    y,
                    width,
                    height,
                    None,
                    None,
                    Some(instance),
                    None,
                )?;
                crate::tray::set_icons(window.0);
                let (sender, requests) = sync_channel(32);
                let browser = Browser::default();
                let result = Rc::downgrade(&browser);
                let appdata = HSTRING::from(directory.as_os_str());
                let loaded_navigation = Rc::new(Cell::new(None));
                let navigation_callback = Rc::clone(&loaded_navigation);
                VIEW.set(Some(View {
                    hwnd: window,
                    browser: Rc::downgrade(&browser),
                    navigation: loaded_navigation.clone(),
                    close: LayoutClose::default(),
                }));
                let editor = Self {
                    window,
                    browser,
                    requests,
                    loaded_navigation,
                    opened_at: std::time::Instant::now(),
                    _apartment: apartment,
                };
                CreateCoreWebView2EnvironmentWithOptions(
                    PCWSTR::null(),
                    &appdata,
                    None,
                    &CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(
                        move |error, environment| {
                            let Some(browser) = result.upgrade() else {
                                return Ok(());
                            };
                            let Some(environment) = environment.filter(|_| error.is_ok()) else {
                                *browser.borrow_mut() = Some(Err(error
                                    .err()
                                    .unwrap_or_else(|| Error::from_hresult(E_FAIL))));
                                return Ok(());
                            };
                            let result = Rc::downgrade(&browser);
                            let owner = environment.clone();
                            let handler = CreateCoreWebView2ControllerCompletedHandler::create(
                                Box::new(move |error, controller| {
                                    let Some(browser) = result.upgrade() else {
                                        return Ok(());
                                    };
                                    let configured = error.and_then(|()| {
                                        let controller = controller
                                            .ok_or_else(|| Error::from_hresult(E_FAIL))?;
                                        let configured =
                                            controller.CoreWebView2().and_then(|web| {
                                                configure(
                                                    &owner,
                                                    &web,
                                                    sender,
                                                    navigation_callback,
                                                )?;
                                                resize(window, &controller);
                                                controller.SetIsVisible(true)?;
                                                Ok(web)
                                            });
                                        match configured {
                                            Ok(web) => Ok((controller, web)),
                                            Err(error) => {
                                                let _ = controller.Close();
                                                Err(error)
                                            }
                                        }
                                    });
                                    *browser.borrow_mut() = Some(configured);
                                    Ok(())
                                }),
                            );
                            let create = environment.cast::<ICoreWebView2Environment10>().and_then(
                                |version| {
                                    let options = version.CreateCoreWebView2ControllerOptions()?;
                                    options.SetIsInPrivateModeEnabled(true)?;
                                    version.CreateCoreWebView2ControllerWithOptions(
                                        window, &options, &handler,
                                    )
                                },
                            );
                            if let Err(error) = create {
                                *browser.borrow_mut() = Some(Err(error));
                            }
                            Ok(())
                        },
                    )),
                )?;
                editor.focus();
                Ok(editor)
            }
        }

        pub fn focus(&self) {
            let cancelled = VIEW.with_borrow_mut(|slot| {
                slot.as_mut()
                    .is_some_and(|v| v.hwnd == self.window && v.close.cancel())
            });
            unsafe {
                if cancelled {
                    EnableWindow(self.window.0, 1);
                }
                let bounds = placement(None, 0);
                let _ = ShowWindow(self.window, SW_RESTORE);
                if let Some(bounds) = bounds {
                    position(self.window, bounds);
                }
                let _ = SetForegroundWindow(self.window);
            }
        }
        // Called by the existing UI pump after processing Open and Post.
        // Only the pump may drop the editor, never a WebView callback.
        pub fn close_ready(&self) -> bool {
            let step = VIEW.with_borrow_mut(|slot| {
                slot.as_mut()
                    .filter(|v| v.hwnd == self.window)
                    .map_or(CloseStep::Wait, |v| {
                        v.close.poll(self.navigation(), Instant::now())
                    })
            });
            let reply = match step {
                CloseStep::Wait => return false,
                CloseStep::Close => return true,
                CloseStep::Cancel => {
                    unsafe {
                        EnableWindow(self.window.0, 1);
                    }
                    return false;
                }
                CloseStep::Probe(reply) => reply,
            };
            let web = self
                .browser
                .borrow()
                .as_ref()
                .and_then(|b| b.as_ref().ok())
                .map(|(_, web)| web.clone());
            let Some(web) = web else { return true };
            let failure = reply.clone();
            let callback = ExecuteScriptCompletedHandler::create(Box::new(move |result, json| {
                reply.complete(result.is_ok(), &json);
                Ok(())
            }));
            if unsafe { web.ExecuteScript(w!("window.keyArcLayoutCloseReady?.()"), &callback) }
                .is_err()
            {
                failure.complete(false, "");
            }
            false
        }

        pub fn visible(&self) -> bool {
            unsafe { IsWindowVisible(self.window).as_bool() }
        }
        pub fn focused(&self) -> bool {
            unsafe { GetForegroundWindow() == self.window }
        }
        pub fn ready(&self) -> bool {
            self.navigation().is_some()
        }
        pub fn navigation(&self) -> Option<u64> {
            self.loaded_navigation.get()
        }
        pub fn alive(&self) -> bool {
            unsafe { IsWindow(Some(self.window)).as_bool() }
        }
        pub fn failed(&self) -> bool {
            self.browser.borrow().as_ref().is_some_and(Result::is_err)
                || !self.ready() && self.opened_at.elapsed() >= std::time::Duration::from_secs(10)
        }

        pub fn pop(&self) -> Option<Request> {
            self.requests.try_recv().ok()
        }

        pub fn post(&self, value: &Value) -> bool {
            let browser = self.browser.borrow();
            let Some(Ok((_, web))) = browser.as_ref() else {
                return false;
            };
            let Ok(json) = serde_json::to_string(value) else {
                return false;
            };
            unsafe { web.PostWebMessageAsJson(&HSTRING::from(json)).is_ok() }
        }
    }

    impl Drop for Editor {
        fn drop(&mut self) {
            VIEW.set(None);
            if let Some(Ok((controller, _))) = self.browser.borrow_mut().take() {
                unsafe {
                    let _ = controller.Close();
                }
            }
            unsafe {
                if self.alive() {
                    let _ = DestroyWindow(self.window);
                }
            }
        }
    }

    unsafe fn configure(
        environment: &ICoreWebView2Environment,
        web: &ICoreWebView2,
        sender: std::sync::mpsc::SyncSender<Request>,
        loaded_navigation: Rc<Cell<Option<u64>>>,
    ) -> Result<()> {
        unsafe {
            let mut event = 0;
            let settings = web.Settings()?;
            settings.SetAreHostObjectsAllowed(false)?;
            settings.SetAreDevToolsEnabled(false)?;
            settings.SetAreDefaultContextMenusEnabled(false)?;
            settings.SetAreDefaultScriptDialogsEnabled(false)?;

            web.add_NavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        let mut raw = PWSTR::null();
                        args.Uri(&mut raw)?;
                        if CoTaskMemPWSTR::from(raw).to_string() != PAGE {
                            args.SetCancel(true)?;
                        }
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            web.add_NavigationCompleted(
                &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut success = false.into();
                        args.IsSuccess(&mut success)?;
                        if success.as_bool() {
                            let mut id = 0;
                            args.NavigationId(&mut id)?;
                            loaded_navigation.set(Some(id));
                        }
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            web.add_FrameNavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        args.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            web.add_NewWindowRequested(
                &NewWindowRequestedEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        args.SetHandled(true)?;
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            web.cast::<ICoreWebView2_4>()?.add_DownloadStarting(
                &DownloadStartingEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        args.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut event,
            )?;

            web.cast::<ICoreWebView2_22>()?
                .AddWebResourceRequestedFilterWithRequestSourceKinds(
                    w!("*"),
                    COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
                    COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL,
                )?;
            let env = environment.clone();
            web.add_WebResourceRequested(&WebResourceRequestedEventHandler::create(Box::new(move |_, args| {
                if let Some(args) = args {
                    let request = args.Request()?;
                    let mut uri = PWSTR::null();
                    request.Uri(&mut uri)?;
                    let uri = CoTaskMemPWSTR::from(uri).to_string();
                    let mut method = PWSTR::null();
                    request.Method(&mut method)?;
                    let resource = (CoTaskMemPWSTR::from(method).to_string() == "GET").then(|| asset(&uri)).flatten();
                    let (stream, status, reason, mime) = match resource {
                        Some((bytes, mime)) => (SHCreateMemStream(Some(bytes)), 200, w!("OK"), mime),
                        None => (SHCreateMemStream(Some(&[])), 404, w!("Not Found"), "text/plain"),
                    };
                    let stream: IStream = stream.ok_or_else(|| Error::from_hresult(E_FAIL))?;
                    let headers = HSTRING::from(format!("Content-Type: {mime}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff"));
                    args.SetResponse(&env.CreateWebResourceResponse(&stream, status, reason, &headers)?)?;
                }
                Ok(())
            })), &mut event)?;

            web.add_WebMessageReceived(
                &WebMessageReceivedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut source = PWSTR::null();
                        args.Source(&mut source)?;
                        let origin = CoTaskMemPWSTR::from(source).to_string();
                        if origin != PAGE {
                            return Ok(());
                        }
                        let mut raw = PWSTR::null();
                        args.WebMessageAsJson(&mut raw)?;
                        let message = CoTaskMemPWSTR::from(raw);
                        let mut len = 0;
                        while len <= MAX_MESSAGE && !raw.is_null() && *raw.as_ptr().add(len) != 0 {
                            len += 1;
                        }
                        if len <= MAX_MESSAGE
                            && let Some(request) =
                                Request::parse(&origin, message.to_string().as_bytes())
                        {
                            let _ = sender.try_send(request);
                        }
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            let english = include_str!("../../Resources/en.json");
            let init = wide(&format!("window.keyArcEnglish = {english};"));
            let browser = web.clone();
            web.AddScriptToExecuteOnDocumentCreated(
                PCWSTR(init.as_ptr()),
                &AddScriptToExecuteOnDocumentCreatedCompletedHandler::create(Box::new(
                    move |result, _| {
                        result?;
                        browser.Navigate(&HSTRING::from(PAGE))
                    },
                )),
            )
        }
    }
}

#[cfg(any(target_env = "msvc", feature = "webview2-check"))]
pub use implementation::Editor;

#[cfg(not(any(target_env = "msvc", feature = "webview2-check")))]
pub struct Editor;

#[cfg(not(any(target_env = "msvc", feature = "webview2-check")))]
impl Editor {
    pub fn open(_: &Path) -> io::Result<Self> {
        Err(io::Error::other(
            "Static WebView2 is available in the MSVC build",
        ))
    }
    pub fn focus(&self) {}
    pub fn close_ready(&self) -> bool {
        false
    }
    pub fn visible(&self) -> bool {
        false
    }
    pub fn focused(&self) -> bool {
        false
    }
    pub fn navigation(&self) -> Option<u64> {
        None
    }
    pub fn alive(&self) -> bool {
        false
    }
    pub fn failed(&self) -> bool {
        true
    }
    pub fn pop(&self) -> Option<Request> {
        None
    }
    pub fn post(&self, _: &Value) -> bool {
        false
    }
}
