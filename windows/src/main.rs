#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
mod capture;
#[cfg(windows)]
mod desktop;
#[cfg(windows)]
mod editor;
#[cfg(windows)]
mod login;
#[cfg(windows)]
mod pipe;
#[cfg(windows)]
mod platform;
#[cfg(windows)]
mod routing;
#[cfg(windows)]
mod tray;
#[cfg(windows)]
mod update_win;

#[cfg(windows)]
fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|arg| arg == "--cli") {
        if !platform::device_sharing() {
            std::process::exit(2);
        }
        let subcommands = if args.get(1).is_some_and(|arg| arg == "kvm") {
            &args[2..]
        } else {
            &[]
        };
        std::process::exit(pipe::cli(subcommands));
    }
    use std::path::Path;
    if let [mode, directory, handle] = args.as_slice()
        && matches!(mode.as_str(), "--update-apply" | "--update-recover")
    {
        let result = handle
            .parse()
            .map_err(std::io::Error::other)
            .and_then(|handle| {
                if mode == "--update-apply" {
                    update_win::apply(Path::new(directory), handle)
                } else {
                    update_win::recover(Path::new(directory), handle)
                }
            });
        if let Err(error) = result {
            platform::show_error(&error.to_string());
        }
        return;
    }
    let updated = if let [mode, directory] = args.as_slice()
        && mode == "--updated"
    {
        Some(Path::new(directory))
    } else {
        None
    };
    if let Err(error) = platform::run(updated) {
        platform::show_error(&error.to_string());
    }
}

#[cfg(not(windows))]
fn main() {}
