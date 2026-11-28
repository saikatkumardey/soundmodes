# SoundModes

A free, open-source menu-bar app that makes everything your Mac plays sound better. Pick a mode and all system audio goes through it.

<p align="center"><img src="docs/screenshot.png" width="440" alt="The SoundModes menu with Cinema selected, 3D Surround on, Boost +3, and per-app volume for Music, Safari and zoom.us"></p>

| Mode | What it does |
|---|---|
| Voice / Dialogue | Clearer speech, less rumble, centered voices lifted |
| Cinema | Full range with a bit of bass and width, dialogue kept on top |
| Night | Whispers up, explosions down, less bass for the neighbours |
| Music, Ambient Music | Balanced everyday EQ, wider image, a touch of hall |
| Gaming | Footsteps and positional cues up, rumble down |
| Bass Boost | More low end, with sub-bass the speakers can't play filtered out |
| Clarity | More detail without changing the character |
| Tinnitus / Sensitive | Takes the sharp 2–8 kHz range down, warms the bass, tames sudden peaks |

Every mode is level-matched to Off, so switching changes the sound, not the volume.

Also included:

- **Strength.** Scale any mode from subtle to strong.
- **Per-app volume.** Turn one app down without touching the rest.
- **3D Surround** for headphones.
- **Boost.** Up to +12 dB, capped at +6 dB on built-in speakers to protect them.
- **Voice Isolation (experimental).** An AI model ([DeepFilterNet](https://github.com/Rikorose/DeepFilterNet)) keeps voices and removes music and noise in real time. It is an optional 12 MB download from the menu.

Requires macOS 14.2 or later on Apple silicon.

## Install

1. Download `SoundModes-x.y.z.zip` from [Releases](https://github.com/saikatkumardey/soundmodes/releases). Safari unzips it for you. Drag **SoundModes** into **Applications**.
2. Open it. macOS blocks the first launch because the app isn't notarized by Apple yet.
3. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to SoundModes.
4. Allow **system audio recording** when asked. SoundModes needs this to process your audio.

Prefer a disk image? `SoundModes-x.y.z.dmg` works too, but macOS blocks the `.dmg` itself first, so you do the **Open Anyway** step twice: once for the disk image, once for the app.

Run it from Applications, not Downloads, or Launch at Login may not stick.

## Privacy

Audio is processed on your Mac and never leaves it. The only network request is the optional Voice Isolation download, which comes from this repo's releases and is checked against a pinned SHA-256 before it is loaded.

## Build from source

Needs only the Xcode Command Line Tools.

```sh
./build.sh        # builds SoundModes.app
./check.sh        # every mode must play within 0.5 dB of Off
./package.sh      # optional: SoundModes-$VERSION.zip and .dmg
```

Voice Isolation needs Rust and a DeepFilterNet checkout next to this folder:

```sh
git clone https://github.com/Rikorose/DeepFilterNet.git ../DeepFilterNet
./voicepack.sh --install   # builds VoicePack.zip, pins its hash, installs it locally
./build.sh
```

Releases are built by CI. Pushing a tag like `v0.2.0` builds the app and its voice pack together and publishes both.

## License

MIT. Voice Isolation uses DeepFilterNet, licensed MIT/Apache-2.0.
