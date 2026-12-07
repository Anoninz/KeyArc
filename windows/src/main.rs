#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
mod pipe;
#[cfg(windows)]
mod platform;

#[cfg(windows)]
fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|arg| arg == "--cli") {
        let subcommands = if args.get(1).is_some_and(|arg| arg == "kvm") {
            &args[2..]
        } else {
            &[]
        };
        std::process::exit(pipe::cli(subcommands));
    }
    if let Err(error) = platform::run() {
        platform::show_error(&error.to_string());
    }
}

#[cfg(not(windows))]
fn main() {}
