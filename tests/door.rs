//! Tests with throwaway keys, made anew in each run. No network is used.

use std::sync::{Arc, Mutex};

use hello_door::{ANSWER, COMMAND, Event, Log, USER, answer, config, host_key, parse_phone_key};
use russh::client::{self, AuthResult};
use russh::keys::ssh_key::PublicKey;
use russh::keys::{Algorithm, PrivateKey, PrivateKeyWithHashAlg, PublicKeyOrCertificate};
use russh::{Channel, ChannelMsg, MethodKind};

fn throwaway() -> PrivateKey {
    PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).expect("a throwaway key")
}

/// A caller that knows which door key to expect.
struct Caller {
    expected: PublicKey,
}

impl client::Handler for Caller {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        shown: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        Ok(*shown == PublicKeyOrCertificate::from(self.expected.clone()))
    }
}

struct Trial {
    phone: PrivateKey,
    door: PrivateKey,
    events: Arc<Mutex<Vec<Event>>>,
}

impl Trial {
    fn new() -> Self {
        Self {
            phone: throwaway(),
            door: throwaway(),
            events: Arc::default(),
        }
    }

    /// Starts the door and connects a caller that expects `expected`.
    async fn connect(&self, expected: &PrivateKey) -> Result<client::Handle<Caller>, russh::Error> {
        let (near, far) = tokio::io::duplex(64 * 1024);
        let events = Arc::clone(&self.events);
        let log: Log = Arc::new(move |event| events.lock().expect("events").push(event));
        tokio::spawn(answer(
            config(self.door.clone()),
            far,
            self.phone.public_key().clone(),
            log,
        ));
        let caller = Caller {
            expected: expected.public_key().clone(),
        };
        client::connect_stream(Arc::new(client::Config::default()), near, caller).await
    }

    /// A caller that has signed in with the phone's key.
    async fn signed_in(&self) -> client::Handle<Caller> {
        let mut caller = self.connect(&self.door).await.expect("a connection");
        assert!(sign_in(&mut caller, USER, &self.phone).await.success());
        caller
    }

    fn saw(&self, event: Event) -> bool {
        self.events.lock().expect("events").contains(&event)
    }
}

async fn sign_in(caller: &mut client::Handle<Caller>, user: &str, key: &PrivateKey) -> AuthResult {
    let key = PrivateKeyWithHashAlg::new(Arc::new(key.clone()), None);
    caller
        .authenticate_publickey(user, key)
        .await
        .expect("an answer to the sign-in")
}

/// The door itself said no. A connection that merely died names no way in.
fn refused(result: &AuthResult) {
    match result {
        AuthResult::Failure {
            remaining_methods, ..
        } => assert!(remaining_methods.contains(&MethodKind::PublicKey)),
        AuthResult::Success => panic!("the door let a stranger in"),
    }
}

/// Whether the door said yes to the last request on this channel.
async fn allowed(channel: &mut Channel<client::Msg>) -> bool {
    loop {
        match channel.wait().await {
            Some(ChannelMsg::Success) => return true,
            Some(ChannelMsg::Failure) => return false,
            Some(ChannelMsg::Data { .. } | ChannelMsg::ExtendedData { .. }) => {
                panic!("the door sent text for a request it should refuse")
            }
            Some(_) => {}
            None => panic!("the door closed without an answer"),
        }
    }
}

/// Everything said on the channel, and the exit status.
async fn listen(channel: &mut Channel<client::Msg>) -> (Vec<u8>, Option<u32>) {
    let (mut said, mut status) = (Vec::new(), None);
    while let Some(message) = channel.wait().await {
        match message {
            ChannelMsg::Data { data } => said.extend_from_slice(&data),
            ChannelMsg::ExitStatus { exit_status } => status = Some(exit_status),
            _ => {}
        }
    }
    (said, status)
}

#[tokio::test]
async fn the_phone_key_is_accepted_and_hears_hello() {
    let trial = Trial::new();
    let caller = trial.signed_in().await;
    let mut channel = caller.channel_open_session().await.expect("a channel");
    channel.exec(true, "hello\n").await.expect("sent");
    let (said, status) = listen(&mut channel).await;
    assert_eq!(said, ANSWER.as_bytes());
    assert_eq!(status, Some(0));
    assert!(trial.saw(Event::KeyAccepted));
    assert!(trial.saw(Event::Answered));
}

#[tokio::test]
async fn any_other_key_is_refused() {
    let trial = Trial::new();
    let mut caller = trial.connect(&trial.door).await.expect("a connection");
    refused(&sign_in(&mut caller, USER, &throwaway()).await);
    // The door's own key opens nothing either.
    refused(&sign_in(&mut caller, USER, &trial.door).await);
    assert!(trial.saw(Event::KeyRefused));
    assert!(!trial.saw(Event::KeyAccepted));
}

#[tokio::test]
async fn the_phone_key_under_another_name_is_refused() {
    let trial = Trial::new();
    let mut caller = trial.connect(&trial.door).await.expect("a connection");
    refused(&sign_in(&mut caller, "root", &trial.phone).await);
    assert!(trial.saw(Event::KeyRefused));
    assert!(!trial.saw(Event::KeyAccepted));
}

#[tokio::test]
async fn no_key_and_a_password_are_refused() {
    let trial = Trial::new();
    let mut caller = trial.connect(&trial.door).await.expect("a connection");
    let none = caller.authenticate_none(USER).await.expect("an answer");
    refused(&none);
    let password = caller.authenticate_password(USER, "hello").await;
    refused(&password.expect("an answer"));
}

#[tokio::test]
async fn no_shell_terminal_files_or_settings() {
    let trial = Trial::new();
    let caller = trial.signed_in().await;
    let mut channel = caller.channel_open_session().await.expect("a channel");

    channel.request_shell(true).await.expect("sent");
    assert!(!allowed(&mut channel).await, "shell");
    let terminal = channel.request_pty(true, "xterm", 80, 24, 0, 0, &[]);
    terminal.await.expect("sent");
    assert!(!allowed(&mut channel).await, "terminal");
    channel.request_subsystem(true, "sftp").await.expect("sent");
    assert!(!allowed(&mut channel).await, "sftp");
    channel.set_env(true, "PATH", "/tmp").await.expect("sent");
    assert!(!allowed(&mut channel).await, "environment");
    let x11 = channel.request_x11(true, false, "MIT-MAGIC-COOKIE-1", "00", 0);
    x11.await.expect("sent");
    assert!(!allowed(&mut channel).await, "x11");
    channel.agent_forward(true).await.expect("sent");
    assert!(!allowed(&mut channel).await, "agent");

    // The refusals above did not come from a channel that was broken.
    channel.exec(true, COMMAND).await.expect("sent");
    assert_eq!(listen(&mut channel).await.0, ANSWER.as_bytes());
}

#[tokio::test]
async fn no_other_command_is_answered() {
    let trial = Trial::new();
    let caller = trial.signed_in().await;
    let mut channel = caller.channel_open_session().await.expect("a channel");
    for command in [
        "",
        "Hello",
        "hello; id",
        "hello\nid",
        "$(id)",
        "sh",
        "scp -f /etc/hosts",
        "sftp-server",
    ] {
        channel.exec(true, command).await.expect("sent");
        assert!(!allowed(&mut channel).await, "{command:?}");
    }
    assert!(!trial.saw(Event::Answered));
}

#[tokio::test]
async fn no_forwarding_in_either_direction() {
    let trial = Trial::new();
    let caller = trial.signed_in().await;
    let onward = caller.channel_open_direct_tcpip("127.0.0.1", 22, "127.0.0.1", 1);
    assert!(onward.await.is_err(), "onward");
    let socket = caller.channel_open_direct_streamlocal("/var/run/any.sock");
    assert!(socket.await.is_err(), "onward to a socket");
    assert!(caller.tcpip_forward("127.0.0.1", 0).await.is_err(), "back");
    let back = caller.streamlocal_forward("/tmp/any.sock");
    assert!(back.await.is_err(), "back to a socket");
}

#[tokio::test]
async fn only_one_channel() {
    let trial = Trial::new();
    let caller = trial.signed_in().await;
    let _first = caller.channel_open_session().await.expect("a channel");
    assert!(caller.channel_open_session().await.is_err());
}

/// This shows that a caller which remembers the door notices a false one.
/// It does not show that every phone app is such a caller.
#[tokio::test]
async fn a_changed_door_key_is_noticed_before_sign_in() {
    let trial = Trial::new();
    let remembered = throwaway();
    let result = trial.connect(&remembered).await;
    assert!(matches!(result, Err(russh::Error::UnknownKey)));
    assert!(trial.events.lock().expect("events").is_empty());
}

#[test]
fn only_a_plain_ed25519_phone_key_is_taken() {
    let line = throwaway().public_key().to_openssh().expect("a line");
    assert!(parse_phone_key(&line).is_ok());
    assert!(parse_phone_key("").is_err());
    assert!(parse_phone_key("ssh-ed25519 AAAA").is_err());
}

#[test]
fn the_door_key_is_private_kept_and_never_replaced() {
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};

    let folder = tempfile::tempdir().expect("a folder");
    let path = folder.path().join("door-key");
    assert!(host_key::load(&path).is_err(), "a missing key is an error");
    let made = host_key::create(&path).expect("made");
    assert_eq!(
        fs::metadata(&path).expect("there").permissions().mode() & 0o777,
        0o600
    );
    assert!(host_key::create(&path).is_err(), "never replaced");
    let read = host_key::load(&path).expect("read");
    assert_eq!(host_key::fingerprint(&made), host_key::fingerprint(&read));

    let link = folder.path().join("link");
    symlink(&path, &link).expect("linked");
    assert!(host_key::load(&link).is_err(), "a link is refused");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).expect("opened");
    assert!(host_key::load(&path).is_err(), "readable by others");
}
