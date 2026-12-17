<p align="center">
  <img src="docs/banner.svg" alt="Mac2Tab: use an Android tablet as a second monitor for your Mac over USB" width="820">
</p>

<h1 align="center">Mac2Tab</h1>

<p align="center">
  <strong>Use your Android tablet as a second monitor for your Mac, over a USB cable.</strong><br>
  A free, open-source Sidecar alternative for Android: a true extended display with touch control.
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple">
  <img alt="Android 8+" src="https://img.shields.io/badge/Android-8.0%2B-3DDC84?logo=android&logoColor=white">
  <img alt="Connection: USB" src="https://img.shields.io/badge/connection-USB%20cable-blue">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-green">
</p>

<p align="center">
  <a href="docs/mac2tab-promo.mp4"><img src="docs/promo-poster.jpg" alt="Play the Mac2Tab promo video" width="720"></a><br>
  <a href="docs/mac2tab-promo.mp4"><strong>▶ Watch the 30-second video</strong></a>
</p>

**Mac2Tab turns an Android tablet into an extra display for a Mac (MacBook Air,
MacBook Pro, iMac, Mac mini or Mac Studio).** Plug the tablet in with a USB cable
and macOS sees a new monitor. You can drag windows onto it, arrange it left or
right of your screen in System Settings → Displays, and control it by touch.
It extends your desktop rather than mirroring it, and it needs no Wi-Fi, no
account and no root access.

- **Real second screen.** macOS treats the tablet as its own display, not a copy of your main one.
- **Wired over USB.** Video goes through the cable using Android's USB debugging connection, with no router in between.
- **Touch works.** Tap to click, drag to move windows, two fingers to scroll, two-finger tap to right-click.
- **Sharp on high-resolution tablets.** Retina (2x) scaling is used when the tablet's screen is dense enough.
- **One-step start.** The Mac app installs and opens the tablet app for you whenever you plug in.
- **Free and open source** under the MIT license. Written in Swift (Mac) and Kotlin (Android).

## Contents

- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Install](#install)
- [One-time setup](#one-time-setup)
- [Use](#use)
- [How Mac2Tab compares](#how-mac2tab-compares)
- [FAQ](#faq)
- [Troubleshooting](#troubleshooting)
- [Development](#development)
- [License](#license)

## How it works

```
Mac                                              Android tablet
virtual display (CGVirtualDisplay)
   │  ScreenCaptureKit
   ▼
H.264 hardware encoder (VideoToolbox)
   │                         USB cable
   └──── adb port forward ═════════════════▶ hardware H.264 decoder (MediaCodec)
                                                    │
pointer and scroll events ◀═══════ touches ══════ full-screen view
```

1. The Mac app creates a virtual display sized to the tablet's screen. macOS
   handles it like a plugged-in monitor.
2. It captures that display, compresses it with the Mac's hardware H.264
   encoder and sends it through the USB cable using `adb` port forwarding.
3. The tablet app decodes the video with the tablet's hardware decoder and
   shows it full screen.
4. Touches travel back down the same cable and become clicks, drags and
   scrolls on the Mac.

The wire format is documented in [`protocol/PROTOCOL.md`](protocol/PROTOCOL.md).

## Requirements

- A Mac running **macOS 14 Sonoma or later**.
- An **Android tablet running Android 8.0 or later**.
- A **USB data cable**. Many charge-only cables carry no data.
- To build from source: Xcode or the Command Line Tools (Swift 6), JDK 17 or 21,
  and the Android SDK (platform 36). `adb` comes with the Android SDK, or
  install it with `brew install android-platform-tools`.

Tested on a Redmi Pad (MediaTek MT8781, 2560×1600, Android 16) with an
Apple M3 MacBook.

## Install

There is no prebuilt download yet, so Mac2Tab is built from source:

```sh
git clone https://github.com/probroker4/Mac2Tab.git
cd Mac2Tab
mac/scripts/signing-identity.sh   # once: a local certificate so macOS remembers permissions
mac/scripts/bundle.sh             # builds the Mac app with the tablet app inside it
open mac/build/Mac2Tab.app
```

`bundle.sh` builds both apps and produces `mac/build/Mac2Tab.app`, a menu bar app.
Move it to `/Applications` if you like.

## One-time setup

**On the tablet**

1. Open **Settings → About tablet** and tap **Build number** seven times to
   unlock Developer options.
2. Open **Settings → System → Developer options** and turn on **USB debugging**.
3. Xiaomi, Redmi and POCO tablets only: in Developer options, also turn on
   **Install via USB**.
4. Plug the tablet into the Mac. When it asks **Allow USB debugging?**, tick
   **Always allow from this computer** and tap **Allow**.

**On the Mac**

Mac2Tab needs two permissions, and asks for each the first time it needs it.
You can also grant them in **System Settings → Privacy & Security**:

- **Screen & System Audio Recording**, to capture the virtual display.
- **Accessibility**, to turn touches into clicks and scrolling. Without it the
  picture still works but touch does not.

Quit and reopen Mac2Tab after granting Screen Recording.

## Use

Plug in the tablet. Mac2Tab installs and opens the tablet app, and the tablet
appears as a display within a few seconds. Choose **Arrange Displays…** in the
menu to place it next to your Mac's screen.

| Gesture on the tablet | What the Mac gets |
|---|---|
| Tap | Click |
| Double tap | Double click |
| Drag one finger | Click and drag |
| Drag two fingers | Scroll |
| Quick two-finger tap | Right click |

The menu bar icon also offers Pause, Reconnect, **Resolution** (Automatic,
Sharpest, Most Space), **Quality** (8, 16 or 30 Mbps), Reinstall Tablet App
and Open at Login.

## How Mac2Tab compares

| | Mac2Tab | Apple Sidecar | Other second-screen apps |
|---|---|---|---|
| Android tablet as a Mac display | Yes | No, iPad only | Varies; several are paid or need a Windows PC |
| Extends the desktop (not a mirror) | Yes | Yes | Varies |
| Works over a USB cable | Yes | Yes | Often Wi-Fi only |
| Price | Free | Free with macOS | Often paid |
| Open source | Yes (MIT) | No | Mostly no |

Mac2Tab does one thing: it gives a Mac an extra display on an Android tablet,
over a cable. It does not carry audio, a keyboard on the tablet or
pressure-sensitive stylus input (yet).

## FAQ

### Can I use an Android tablet as a second monitor for my Mac?

Yes. macOS's built-in Sidecar only works with iPads, but Mac2Tab does the same
job for Android tablets. It adds a real extended display to your Mac and shows
it on the tablet over USB.

### Is there a Sidecar for Android?

Not from Apple. Mac2Tab is an open-source alternative that gives Android
tablets the same role: an extra screen you can move windows onto and touch.

### Does Mac2Tab need Wi-Fi?

No. Everything goes through the USB cable, so it works on networks that block
device-to-device traffic, on planes and with no network at all.

### Does it mirror my screen or extend it?

It extends. The tablet is a separate display with its own space, so you can
keep a chat, notes or a reference document there while you work on the main
screen.

### Does it need root, an account or a subscription?

No. The only change on the tablet is turning on USB debugging. There is no
account, no subscription and nothing to pay.

### Does it work with a MacBook Air or MacBook Pro?

Yes. It runs on Macs with macOS 14 Sonoma or later and was developed and
tested on an Apple M3 MacBook. Intel Macs on macOS 14 should work but have not
been tested.

### Which Android tablets work?

Tablets on Android 8.0 or later with a hardware H.264 video decoder, which
almost every tablet has, such as Samsung Galaxy Tab, Lenovo Tab, Xiaomi and
Redmi Pad, and OnePlus Pad models. If a tablet's decoder cannot handle its
full screen resolution, Mac2Tab picks the largest size it can and scales it to
fit. So far only the Redmi Pad listed under [Requirements](#requirements) has
been tested; reports from other tablets are welcome.

### How much lag is there?

The video is hardware encoded and decoded with low-latency settings, and the
USB link itself round-trips in about 5 ms in testing. End-to-end lag from the
Mac to the tablet's screen has not been measured yet. Mac2Tab is meant for
productivity work, not fast games.

### Is it safe?

The tablet app only accepts connections that come through `adb`, so other
apps on the tablet cannot read your Mac's screen or send clicks. Anyone with
USB debugging access to the tablet can, so turn USB debugging off when you
lend the tablet out.

## Troubleshooting

Run `scripts/doctor.sh` first. It reports whether adb, the tablet, the tablet
app and both permissions are in place.

- **"Allow USB debugging on the tablet"**: unlock the tablet and accept the
  prompt. If no prompt appears, unplug and replug the cable, or try another
  cable.
- **"The tablet refused to install the Mac2Tab app"**: on Xiaomi, Redmi and
  POCO tablets turn on **Install via USB** in Developer options (you may need
  to sign in to a Mi account), then choose **Reconnect**.
- **The tablet stays on "Waiting for your Mac"**: choose **Reconnect** in the menu.
- **The tablet shows a black screen**: Screen Recording has not been granted,
  or Mac2Tab has not been reopened since it was.
- **"This tablet cannot show the display at this size"**: choose a different
  **Resolution** in the menu.
- **Touches do nothing**: grant Accessibility.
- **macOS keeps asking for a permission you already granted**: the app's
  signature changed. Run `mac/scripts/signing-identity.sh` once, rebuild, then
  clear the old grant and grant it again:

  ```sh
  tccutil reset ScreenCapture dev.extend.mac
  tccutil reset Accessibility dev.extend.mac
  ```

## Development

```
mac/        Swift package: menu bar app, virtual display, capture, encoder, USB link
android/    Kotlin tablet app: socket server, decoder, touch input
protocol/   wire format and shared test vectors
scripts/    end-to-end checks, test vector generator, doctor
```

```sh
mac/scripts/test.sh                          # Swift unit tests
sh android/build.sh :app:testDebugUnitTest   # Kotlin unit tests
node scripts/gate.mjs <check>                # one end-to-end check (listed in the script header)
mac/.build/release/extendctl stream          # run a session to a plugged-in tablet from Terminal
```

`swift test` on its own finds no tests when only the Command Line Tools are
installed; use `mac/scripts/test.sh`.

The virtual display uses `CGVirtualDisplay`, a private macOS API that other
display tools also rely on. Apple can change it in any macOS update;
`mac/.build/release/extendctl display-probe` checks that it still works.

Contributions are welcome. Bug reports that include your tablet model, Android
version and Mac model are especially useful.

## License

[MIT](LICENSE) © Krishiv Thummalapalli
