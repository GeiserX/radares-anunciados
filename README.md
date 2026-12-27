<p align="center">
  <img src="docs/images/banner.svg" alt="Radares Anunciados: Que el radar no te pille" width="100%">
</p>

<h1 align="center">Radares Anunciados</h1>

<p align="center">
  <a href="https://github.com/GeiserX/radares-anunciados/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/GeiserX/radares-anunciados/ci.yml?style=flat-square&label=CI" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/GeiserX/radares-anunciados?style=flat-square" alt="License"></a>
  <a href="https://owndata.club/projects/radares-anunciados/"><img src="https://owndata.club/assets/badge/member.svg" alt="Member of OwnDataClub"></a>
</p>

Radares Anunciados is an iPhone app that warns a driver before the speed radars announced in Spain: the DGT's fixed and section radars, its mobile-radar stretches, the weekly lists of local police and OpenStreetMap. It speaks the warning through the car's audio and posts it as a Time Sensitive notification, with the phone locked in a pocket and the app not opened that day.

## Android testers wanted

**We need your help.** If you find Radares Anunciados useful, please join the Google Play test. Google only lets us publish the app after 12 people have been in the test for 14 days in a row.

1. Join the [testers group](https://groups.google.com/g/geiserx-android-testers) with the Google account you use in the Play Store.
2. Open the [test page](https://play.google.com/apps/testing/io.github.geiserx.radares) with the same account and tap **Become a tester**.
3. Tap **download it on Google Play**, install the app, and keep it installed until the test ends.

More details and help: [issue #54](https://github.com/GeiserX/radares-anunciados/issues/54).

## Features

- Spoken warning once per radar, at a distance that grows with speed (347 m at 50 km/h, 833 m at 120 km/h).
- Only radars ahead and in your direction of travel; a radar for the other carriageway is shown, not spoken.
- Mobile-radar and average-speed stretches with the remaining distance, and "Fin de tramo" at the end.
- Every warning is also a Time Sensitive notification on the phone, drawn by iOS; nothing to open, nothing to leave on screen.
- In a CarPlay car the warning shows on the car screen too (iOS 18.4 or later, the app is a CarPlay driving-task app).
- Starts on its own when you drive, like a notification app: iOS wakes it when the car moves.
- Works offline: the radar list is on the phone, refreshed every 6 hours, with a copy bundled for the first drive.
- An Estado screen that checks every link of the chain, and a "Probar aviso" button that runs a test warning through it.
- No account, no server, no ads, no tracking. Spanish and English.

## Quick start

A TestFlight beta is coming with the first build; the link will be here. The app needs an iPhone with iOS 18 or later.

To build it yourself on a Mac with Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
git clone https://github.com/GeiserX/radares-anunciados && cd radares-anunciados
swift test                                   # the RadaresCore package
xcodegen generate --spec App/project.yml && open App/RadaresAnunciados.xcodeproj
```

On first launch the app walks you through three screens: location (allow "Always" and Precise Location), notifications and Motion, and Estado.

### Android

Android 8.0 or later. Download `radares-anunciados-X.Y.Z.apk` from the newest [`android-v*` release](https://github.com/GeiserX/radares-anunciados/releases), check its signing certificate against the fingerprint in [docs/ANDROID.md](docs/ANDROID.md#verifying-a-download), and install it. The app then asks for three permissions:

1. Location, precise. Then "Allow all the time" on the settings page the app opens: the drive starts with the app closed, which Android allows only with background location.
2. Notifications, for the warning banner.
3. Physical activity, so Android tells the app when you get into a car.

Android 8 and 9 ask only for the location: there it also covers the closed app, and the other two need no question.

An APK installed this way speaks every warning through the car speakers when the phone is on Android Auto. The banner on the Android Auto screen and the app's radar screen in the car appear only when the app is installed from Google Play; [docs/ANDROID-AUTO.md](docs/ANDROID-AUTO.md) explains why.

## How it works

1. When the car starts moving, Apple's significant-change and region services wake the app; a GPS probe confirms you are driving.
2. While you drive, one fix a second goes through the alert engine in `RadaresCore`, a Swift package with no platform code.
3. A radar fires when it is ahead, you are closing on it, it is within 25 seconds of driving (300 m to 1 km), and its direction matches yours.
4. The warning goes out by voice and as a Time Sensitive notification, each one logged with its outcome.
5. When you stop for good the app ends the drive, re-arms a 400 m fence around where you parked, and goes back to sleep without GPS.
6. The radar list comes from the public feed of [radares-anunciados-ha](https://github.com/GeiserX/radares-anunciados-ha), checked and replaced atomically.

## Data, privacy and the law

The app warns from published positions only. Spain's Reglamento General de Circulación, [art. 18.3](https://www.boe.es/buscar/act.php?id=BOE-A-2003-23514#a18), bans radar detectors and jammers and leaves out of that ban "los mecanismos de aviso que informan de la posición de los sistemas de vigilancia del tráfico". The app never senses, receives or interferes with a radar signal. Respect the speed limits.

Sources and licences: DGT (CC BY 4.0), the local police weekly lists of León (ILEÓN, CC BY-NC 4.0) and Murcia (La Opinión de Murcia), and © OpenStreetMap contributors (ODbL 1.0); the database is under ODbL 1.0. Every radar keeps its source's attribution, and the app shows them on its sources screen. See [NOTICE](NOTICE).

The app never uploads your location. Alert positions leave the phone only if you export the event log and share it. The network requests are the download of the public radar list and, on Android, the map tiles. Details in [PRIVACY.md](PRIVACY.md).

On Android the app uses Google Play services for location and activity recognition, the one Google dependency; there is no analytics, Firebase or Google Maps SDK, and the map uses OpenStreetMap tiles.

## Documentation

- [Design](docs/DESIGN.md): the alert model, location strategy, surfaces, data and health checks
- [Spec](docs/SPEC.md): the platform-neutral rules and the route vectors, the contract for Android
- [Device verification](docs/VERIFY.md): what only a real iPhone and a real drive can prove
- [CarPlay](docs/CARPLAY.md): the driving-task scene, the notification on the car screen and its rules
- [Android](docs/ANDROID.md): the Android app, how it detects a drive, builds and verifies a download
- [Android Auto](docs/ANDROID-AUTO.md): the banner on the car screen, the car app and the Google Play rule
- [Contributing](CONTRIBUTING.md) and [Security](SECURITY.md)

### Releasing

`.github/workflows/release.yml` archives and uploads to TestFlight on a `vX.Y.Z` tag that matches `MARKETING_VERSION` in `App/project.yml`. Before tagging, bump `CURRENT_PROJECT_VERSION` (every upload needs a higher one) and refresh the bundled feed with `scripts/update-snapshot.sh` if it is older than 30 days. The workflow needs:

- Six repository secrets: `APPSTORE_ISSUER_ID`, `APPSTORE_KEY_ID`, `APPSTORE_PRIVATE_KEY` (an App Store Connect API key with App Manager access), `DIST_CERTIFICATE_P12` and `DIST_CERTIFICATE_PASSWORD` (the Apple Distribution certificate, base64), and `PROFILE_APP` (the provisioning profile, base64).
- One App Store provisioning profile named exactly `Radares App Store` (App ID `io.github.geiserx.radares`).
- The App ID must have the **Time Sensitive Notifications** and **CarPlay Driving Task** capabilities enabled before the profile is generated: `App/project.yml` writes `com.apple.developer.usernotifications.time-sensitive` and `com.apple.developer.carplay-driving-task` into the entitlements, and `xcodebuild archive` fails with "doesn't include the … capability" against a profile made without them. Regenerate and re-upload `PROFILE_APP` after enabling them, and again at every profile renewal.

The Android app has its own workflow, `.github/workflows/android-release.yml`, started by an `android-vX.Y.Z` tag on main that matches `VERSION_NAME` in `android/gradle.properties`; `v*` tags never start it, and `android-v*` tags never start the TestFlight upload. It runs the tests, builds a signed APK and AAB, checks the signer against the fingerprint in `docs/ANDROID.md`, and attaches both to a GitHub release. It needs four repository secrets: `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD`. The bundled feed snapshot is shared with iOS and follows the same 30-day rule.

## Useful tools & discounts

If you want the same radar data at home, in Home Assistant or on your own server, these tools and discounts can help:

- **[Seeed Studio](https://www.seeedstudio.com/?ref=z9chjIn)** — Home Assistant Green, a small box to run Home Assistant and the [radares-anunciados-ha](https://github.com/GeiserX/radares-anunciados-ha) radar zones at home.
- **[Hostinger VPS](https://www.hostinger.com/vps-hosting?REFERRALCODE=ZETQINFOOMAB)** — a Linux VPS with Docker to run the [radares-anunciados-ha](https://github.com/GeiserX/radares-anunciados-ha) feed yourself; **up to 20% off** your first 12+ month plan (code `ZETQINFOOMAB`).
- **[CashPilot](https://github.com/GeiserX/CashPilot)** — another project by the same author: a self-hosted dashboard that puts idle homelab hardware to work.
- More tools and discounts across GeiserX projects: **[geiserx.github.io/referrals](https://geiserx.github.io/referrals/)**.

<sub>Some links above may be affiliate links — if you use them, the author may earn a small commission at no extra cost to you, which helps keep this project maintained. Direct support: [GitHub Sponsors](https://github.com/sponsors/geiserx) · [Buy Me a Coffee](https://www.buymeacoffee.com/geiser).</sub>

## License

[GPL-3.0-or-later](LICENSE). An additional permission for App Store distribution is proposed in [NOTICE](NOTICE).
