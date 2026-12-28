# SoundModes

**Hear the dialogue, not the soundtrack.** A free, open-source menu-bar app that brings voices forward in any video, movie or call your Mac plays. When someone talks, the music dips. When they stop, it comes back.

<p align="center"><img src="docs/screenshot.png" width="440" alt="The SoundModes menu: Voice Focus switched on, a Background slider and Boost"></p>

- **Voice Focus.** One switch, or ⌃⌥V in any app. Speech gets clearer and moves forward, and the sound fades across instead of cutting out.
- **Background.** Choose how far music and noise dip while someone is talking: a little softer, barely there, or gone. Music that is already quiet is left alone.
- **Boost.** Normal, Loud (+6 dB) or Louder (+9 dB). Built-in speakers are limited to Loud, to protect them.

Voice Focus leaves Spotify and Apple Music alone. Songs in a browser are a different story: singing counts as a voice, so the band may dip behind the singer.

Two AI models do the work, both on your Mac. Apple's, built into macOS, spots when someone is talking. With Background set to Removed, [DPDFNet](https://github.com/ceva-ip/DPDFNet), included in the app, plays the voice. The sound is delayed by about 76 ms.

## More

Under **More** you'll also find per-app volume, 3D Surround for headphones, a Strength slider, and other sounds:

| Sound | What it does |
|---|---|
| Cinema | Full range with a bit of bass and width, dialogue kept on top |
| Night | Whispers up, explosions down, less bass for the neighbours |
| Music, Ambient Music | Balanced everyday EQ, wider image, a touch of hall |
| Gaming | Footsteps and positional cues up, rumble down |
| Bass Boost | More low end, with sub-bass the speakers can't play filtered out |
| Clarity | More detail without changing the character |
| Tinnitus / Sensitive | Takes the sharp 2–8 kHz range down, warms the bass, tames sudden peaks |

Every sound is level-matched to Off, so switching changes the sound, not the volume.

Requires macOS 14.2 or later on Apple silicon.

## Install

1. Download `SoundModes-x.y.z.zip` from [Releases](https://github.com/saikatkumardey/soundmodes/releases). Safari unzips it for you. Drag **SoundModes** into **Applications**.
2. Open it. macOS blocks the first launch because the app isn't notarized by Apple yet.
3. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to SoundModes.
4. Allow **system audio recording** when asked. SoundModes needs this to process your audio.

Prefer a disk image? `SoundModes-x.y.z.dmg` works too, but macOS blocks the `.dmg` itself first, so you do the **Open Anyway** step twice: once for the disk image, once for the app.

Run it from Applications, not Downloads, or Launch at Login may not stick.

## Privacy

Audio is processed on your Mac and never leaves it. SoundModes makes no network requests.

## Build from source

Needs the Xcode Command Line Tools. The first build also downloads DPDFNet and ONNX Runtime (about 25 MB).

```sh
./build.sh        # builds SoundModes.app
./check.sh        # levels match, and music dips only when someone talks
./package.sh      # optional: SoundModes-$VERSION.zip and .dmg
```

Releases are built by CI. Pushing a tag like `v0.2.0` builds the app and publishes it.

## License

MIT. Includes DPDFNet (Apache-2.0) and ONNX Runtime (MIT).
