//! A door that accepts one phone key over SSH and answers one word.
//!
//! It has no code to start a program, open a shell, read a file for a caller
//! or forward a connection. Everything not named here is refused.

use std::borrow::Cow;
use std::sync::Arc;
use std::time::Duration;

use russh::keys::ssh_key::PublicKey;
use russh::keys::{Algorithm, PrivateKey};
use russh::server::{
    Auth, ChannelOpenHandle, Config, Handler, Msg, PublicKeyOffer, Session, VerifiedPublicKey,
    start_stream,
};
use russh::{Channel, ChannelId, MethodKind, MethodSet, Preferred, Pty, SshId};
use tokio::io::{AsyncRead, AsyncWrite};

pub mod host_key;

/// The only user name the door knows.
pub const USER: &str = "hello";
/// The only word it answers.
pub const COMMAND: &str = "hello";
/// What it says.
pub const ANSWER: &str = "Hello. The door works.\n";
/// Loopback only. Something else has to carry the phone's connection here.
pub const LISTEN: &str = "127.0.0.1:47022";
/// Long enough to compare the door's fingerprint by ear on the first visit.
pub const CONNECTION_LIMIT: Duration = Duration::from_secs(180);
/// At most this many connections at a time. A device that can reach the door
/// can still fill them all, so the network must let only the phone through.
pub const MAX_CONNECTIONS: usize = 64;

/// What may be logged. No variant carries text from the caller.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    KeyAccepted,
    KeyRefused,
    Answered,
    WordRefused,
    ShellRefused,
    TerminalRefused,
    SubsystemRefused,
}

pub type Log = Arc<dyn Fn(Event) + Send + Sync>;

/// Reads the phone's public key. Only a plain Ed25519 key is taken.
pub fn parse_phone_key(line: &str) -> Result<PublicKey, &'static str> {
    let key = PublicKey::from_openssh(line.trim()).map_err(|_| "the phone key is not readable")?;
    if key.algorithm() != Algorithm::Ed25519 {
        return Err("the phone key is not an Ed25519 key");
    }
    Ok(key)
}

/// The settings of the door, with its own key.
pub fn config(host_key: PrivateKey) -> Arc<Config> {
    let mut config = Config::default();
    // Do not tell strangers the library version.
    config.server_id = SshId::Standard(Cow::Borrowed("SSH-2.0-hello"));
    config.methods = MethodSet::from(&[MethodKind::PublicKey][..]);
    config.keys = vec![host_key];
    config.max_auth_attempts = 3;
    config.max_channels = 1;
    config.inactivity_timeout = Some(CONNECTION_LIMIT);
    config.preferred = Preferred {
        kex: Cow::Borrowed(&[
            russh::kex::CURVE25519,
            russh::kex::CURVE25519_PRE_RFC_8731,
            russh::kex::EXTENSION_SUPPORT_AS_SERVER,
            russh::kex::EXTENSION_OPENSSH_STRICT_KEX_AS_SERVER,
        ]),
        key: Cow::Owned(vec![Algorithm::Ed25519]),
        cipher: Cow::Borrowed(&[
            russh::cipher::CHACHA20_POLY1305,
            russh::cipher::AES_256_GCM,
            russh::cipher::AES_128_GCM,
        ]),
        compression: Cow::Borrowed(&[russh::compression::NONE]),
        ..Preferred::DEFAULT
    };
    Arc::new(config)
}

/// Serves one connection until it ends or the time limit is reached.
pub async fn answer<S>(
    config: Arc<Config>,
    stream: S,
    phone: PublicKey,
    log: Log,
) -> Result<(), russh::Error>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let door = Door {
        phone,
        log,
        channel: None,
        answered: false,
    };
    let connection = async move {
        let (_handle, session) = start_stream(config, stream, door).await?;
        session.await
    };
    // Dropping the session at the limit closes the connection.
    match tokio::time::timeout(CONNECTION_LIMIT, connection).await {
        Ok(result) => result,
        Err(_) => Ok(()),
    }
}

struct Door {
    phone: PublicKey,
    log: Log,
    channel: Option<ChannelId>,
    answered: bool,
}

impl Door {
    fn is_phone(&self, user: &str, key: &PublicKey) -> bool {
        user == USER && key.key_data() == self.phone.key_data()
    }

    fn refuse(
        &self,
        event: Event,
        channel: ChannelId,
        session: &mut Session,
    ) -> Result<(), russh::Error> {
        (self.log)(event);
        session.channel_failure(channel)
    }
}

/// The library refuses by itself what is not written here: password, none and
/// certificate sign-in, X11, forwarding in both directions, sockets, agents.
impl Handler for Door {
    type Error = russh::Error;

    // The key is only named here, not yet proven.
    async fn auth_publickey_offered(
        &mut self,
        user: &str,
        offer: PublicKeyOffer<'_>,
    ) -> Result<Auth, Self::Error> {
        if self.is_phone(user, offer.public_key) {
            Ok(Auth::Accept)
        } else {
            (self.log)(Event::KeyRefused);
            Ok(Auth::reject())
        }
    }

    // The library calls this only after it has checked the signature.
    async fn auth_publickey(
        &mut self,
        user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        if self.is_phone(user, key.public_key) {
            (self.log)(Event::KeyAccepted);
            Ok(Auth::Accept)
        } else {
            (self.log)(Event::KeyRefused);
            Ok(Auth::reject())
        }
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        // One channel for each connection. Dropping `reply` refuses.
        if self.channel.is_none() {
            self.channel = Some(channel.id());
            reply.accept().await;
        }
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        // The bytes are compared, and nothing else is ever done with them.
        if self.answered || data.trim_ascii() != COMMAND.as_bytes() {
            return self.refuse(Event::WordRefused, channel, session);
        }
        self.answered = true;
        session.channel_success(channel)?;
        session.data(channel, ANSWER.as_bytes())?;
        session.exit_status_request(channel, 0)?;
        session.eof(channel)?;
        session.close(channel)?;
        (self.log)(Event::Answered);
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.refuse(Event::ShellRefused, channel, session)
    }

    async fn pty_request(
        &mut self,
        channel: ChannelId,
        _term: &str,
        _col_width: u32,
        _row_height: u32,
        _pix_width: u32,
        _pix_height: u32,
        _modes: &[(Pty, u32)],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.refuse(Event::TerminalRefused, channel, session)
    }

    async fn subsystem_request(
        &mut self,
        channel: ChannelId,
        _name: &str,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.refuse(Event::SubsystemRefused, channel, session)
    }

    async fn env_request(
        &mut self,
        channel: ChannelId,
        _name: &str,
        _value: &str,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        session.channel_failure(channel)
    }

    async fn x11_request(
        &mut self,
        channel: ChannelId,
        _single_connection: bool,
        _protocol: &str,
        _cookie: &str,
        _screen: u32,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        session.channel_failure(channel)
    }
}
