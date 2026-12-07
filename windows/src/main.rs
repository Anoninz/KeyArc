#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
mod platform;

#[cfg(windows)]
fn main() {
    if let Err(error) = platform::run() {
        platform::show_error(&error.to_string());
    }
}

#[cfg(not(windows))]
fn main() {}
