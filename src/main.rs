use std::fmt;
use std::io::{self, Write};
use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use hello_door::{Event, LISTEN, Log, MAX_CONNECTIONS, answer, config, host_key, parse_phone_key};
use tokio::net::TcpListener;
use tokio::sync::Semaphore;

/// The phone's public key is part of the program. No file or setting can add one.
const PHONE_KEY: Option<&str> = option_env!("HELLO_DOOR_PHONE_KEY");

/// Refused keys logged in one run. A stranger must not be able to fill the
/// disk, nor to use up the log so that a later sign-in is missing from it.
const REFUSALS_LOGGED: usize = 10_000;

const USAGE: &str = "usage: hello-door new-key FILE | fingerprint FILE | serve FILE";

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("hello-door: {error}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> io::Result<()> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let [action, file] = args.as_slice() else {
        return Err(io::Error::other(USAGE));
    };
    let file = Path::new(file);
    match action.to_str() {
        Some("new-key") => println!("{}", host_key::fingerprint(&host_key::create(file)?)),
        Some("fingerprint") => println!("{}", host_key::fingerprint(&host_key::load(file)?)),
        Some("serve") => serve(file)?,
        _ => return Err(io::Error::other(USAGE)),
    }
    Ok(())
}

/// Writes a log line. A full disk must not stop the door, so errors are ignored.
fn note(line: fmt::Arguments<'_>) {
    let _ = writeln!(io::stderr(), "hello-door: {line}");
}

fn serve(file: &Path) -> io::Result<()> {
    let phone = PHONE_KEY.ok_or_else(|| io::Error::other("built without a phone key"))?;
    let phone = parse_phone_key(phone).map_err(io::Error::other)?;
    let config = config(host_key::load(file)?);
    let refusals = AtomicUsize::new(0);
    let log: Log = Arc::new(move |event| {
        if event == Event::KeyRefused {
            let before = refusals.fetch_add(1, Ordering::Relaxed);
            if before == REFUSALS_LOGGED {
                note(format_args!("further refused keys are not logged"));
            }
            if before >= REFUSALS_LOGGED {
                return;
            }
        }
        note(format_args!("{event:?}"));
    });

    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(async move {
        let listener = TcpListener::bind(LISTEN).await?;
        let places = Arc::new(Semaphore::new(MAX_CONNECTIONS));
        note(format_args!("listening on {LISTEN}"));
        loop {
            let place = Arc::clone(&places)
                .acquire_owned()
                .await
                .map_err(io::Error::other)?;
            let stream = match listener.accept().await {
                Ok((stream, _)) => stream,
                Err(_) => {
                    // Such as too many open files: wait, do not spin.
                    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
                    continue;
                }
            };
            let (config, phone, log) = (Arc::clone(&config), phone.clone(), Arc::clone(&log));
            tokio::spawn(async move {
                // Errors can quote the caller, so they are not logged.
                let _ = answer(config, stream, phone, log).await;
                drop(place);
            });
        }
    })
}
