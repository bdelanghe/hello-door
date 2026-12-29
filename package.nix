# The program with one phone key built in, made with fixed tools. Its tests run
# as part of the build: if one fails, there is no program.
{
  phoneKey,
  pkgs ? import (fetchTarball {
    # nixpkgs-26.05-darwin, the last release for Intel Macs.
    url = "https://github.com/NixOS/nixpkgs/archive/aefde87989dcb1ffce105c2a24bbfbcc445f413d.tar.gz";
    sha256 = "0jykv91mv1b26lvshq9jyvyr3c6qs18krzh46i1ss944nby0fhv0";
  }) { },
}:
let
  inherit (pkgs.lib) fileset;
in
pkgs.rustPlatform.buildRustPackage {
  pname = "hello-door";
  version = "0.1.0";
  src = fileset.toSource {
    root = ./.;
    fileset = fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
      ./tests
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;
  env.HELLO_DOOR_PHONE_KEY = phoneKey;
  __darwinAllowLocalNetworking = true;
  postInstall = ''
    install -m 0555 ${./macos/off.sh} $out/bin/hello-door-off
  '';
}
