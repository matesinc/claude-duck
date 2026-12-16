# Claude Duck

A small MATES menu bar app for the Mac. When the Claude desktop app reads a message aloud, or listens
while you dictate, Claude Duck pauses Spotify, or lowers it to 10 to 100 % of its volume (your choice in the menu). When Claude
is done, Spotify comes back as it was.

## Install

    curl -fsSL https://github.com/matesinc/claude-duck/releases/latest/download/install.sh | sh

Needs macOS 14.2 or later, the Claude desktop app and Spotify. A music note appears in the menu bar.
The first time Claude talks, macOS asks to let Claude Duck control Spotify and hear system audio: allow both.
It opens at login (switch it off in its menu).

## The menu

- **Pause Spotify** or **Lower Spotify to …**: what happens while Claude talks or listens. The level is a percentage of
  Spotify's own volume, from 10 % to 100 % (100 % leaves it as it is).
- **On**: switch it off for a while without quitting.
- **Open at login**, **Check for updates**, **Show log**, **Quit**.

If you change Spotify by hand while Claude talks (press play, change the volume), Claude Duck leaves it alone.

## How it works

- Core Audio tells the app when the Claude app starts or stops using sound or the microphone. Nothing polls
  while Claude is quiet.
- Claude keeps its sound output open, and silent, for about 30 seconds after it finishes. So while that output
  is open, a process tap reads the level of Claude's own sound (nothing else, nothing recorded) four times a second.
- Spotify is driven through AppleScript and is never launched by Claude Duck.
- Log: `~/Library/Application Support/ClaudeDuck/duck.log`.

## Updates

Installed copies update themselves, silently: 30 seconds after launch, every 4 hours and after waking, they
read `latest.json` from the newest GitHub release of this repository. A newer build is downloaded, checked
(size, SHA-256, bundle identifier, build number, signature and the pinned certificate) and swapped in when
Spotify is not on hold. The updater is adapted from MATES Time Tracker.

To release (needs the signing certificate on your Mac, see below):

    ./release.sh 0.2.0 "What changed"

It builds, signs, and publishes a GitHub release with the zip, `latest.json` and the installer.

## Signing

Releases are signed with the self-signed **MATES Claude Duck Signing** certificate. Its public half is
`signing-cert.pem`; its SHA-256 fingerprint is pinned in `Sources/Updater.swift`. Installed copies refuse an update
signed with anything else, and the stable signature keeps the macOS permissions across updates.
The private key is not in this repository; the maintainer keeps it.

## Build

    VERSION=0.1.0 BUILD=1 ./build.sh

Universal (Apple silicon and Intel). Needs the Xcode command line tools.
