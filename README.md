# hello-door

A small SSH door. It accepts one phone key and answers one word, `hello`, with one line.
It does nothing else.

- It listens on `127.0.0.1:47022` only. There is no option to change that.
- The phone's public key is built into the program: set `HELLO_DOOR_PHONE_KEY` when building.
  Without it the program does not start.
- The user name is `hello`. Passwords, other keys and certificates are refused.
- Shells, terminals, file transfer, other commands and forwarding are refused.
  There is no code in it that starts another program.
- The door's own key is made once with `new-key` and never replaced by the program.

```
hello-door new-key FILE       make the door's key and print its fingerprint
hello-door fingerprint FILE   print the fingerprint again
hello-door serve FILE         open the door
```

The log says what kind of thing happened, never what a caller sent.

`cargo test` uses throwaway keys and no network. `ci/openssh.sh` tries the built program
with the OpenSSH client.

On a Mac, `macos/install.sh COMMIT ssh-ed25519 KEY` builds the door from one commit with nix
and starts it at login, for one user. `hello-door-off`, installed beside the program, switches
it off and deletes nothing unless told `delete`. Judge both by their last line.
CI runs them on Linux with a stand-in for `launchctl`; it does not test them on macOS.

`macos/key-test.sh start` puts a door with a temporary key on the port, to see whether the phone
notices, and `end` puts the real one back. It does so by itself after one hello or 30 minutes.
