//! The door's own key: made once, kept in one private file, never replaced.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

use russh::keys::ssh_key::LineEnding;
use russh::keys::{Algorithm, HashAlg, PrivateKey};

/// Makes a new key file. It fails if anything is already there, so a door
/// can never change its key by accident.
pub fn create(path: &Path) -> io::Result<PrivateKey> {
    let key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).map_err(io::Error::other)?;
    let text = key.to_openssh(LineEnding::LF).map_err(io::Error::other)?;
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(text.as_bytes())?;
    file.sync_all()?;
    Ok(key)
}

/// Reads the key file. A missing key is an error, not a reason to make one.
pub fn load(path: &Path) -> io::Result<PrivateKey> {
    // Check the opened file itself, and that the path is not a link to it.
    let refused = || {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            "the door key must be a plain file that only its owner can read",
        )
    };
    let named = fs::symlink_metadata(path)?;
    if !named.is_file() {
        return Err(refused());
    }
    let mut file = File::open(path)?;
    let about = file.metadata()?;
    let same = (named.dev(), named.ino()) == (about.dev(), about.ino());
    if !same || !about.is_file() || about.mode() & 0o077 != 0 {
        return Err(refused());
    }
    let mut text = Vec::new();
    file.read_to_end(&mut text)?;
    let key = PrivateKey::from_openssh(text).map_err(io::Error::other)?;
    if key.algorithm() != Algorithm::Ed25519 {
        return Err(io::Error::other("the door key is not an Ed25519 key"));
    }
    Ok(key)
}

/// The fingerprint to compare with the one the phone shows.
pub fn fingerprint(key: &PrivateKey) -> String {
    key.public_key().fingerprint(HashAlg::Sha256).to_string()
}
