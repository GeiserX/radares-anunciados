# Privacy policy: Radares Anunciados

Radares Anunciados warns you before announced speed radars in Spain. It has no account, no server, no ads, no analytics and no tracking. The app never uploads your location.

## What the app uses, and why

- **Location.** The app uses your location to measure the distance and direction to the next announced radar. With "Always" permission on iPhone, or "Allow all the time" on Android, it also uses your location when the app is closed or not in use. A trip may start, for example when the phone leaves the place where it was parked. Then the app turns on GPS for up to 60 seconds to check whether you are driving. This check can run while you walk. The app keeps GPS on only while you drive. On iPhone it wakes through Apple's significant-change and region services; on Android through Google Play services (geofences and the fused location provider), and Android shows a silent "driving" notification while it runs. The position is used on the phone and the app never uploads it.
- **Motion and physical activity.** With your permission, the app asks Core Motion (iPhone) or Google Play services activity recognition (Android) whether you are in a car or on foot. This lets it start warning sooner, and turn GPS off sooner when you walk. The answer stays on the phone.
- **Notifications.** The app posts local notifications for warnings and, at most once a day, a notice when something stops it from warning. They are created on the phone; there are no push notifications.

## What the app downloads

The radar list, a public file at https://geiserx.github.io/radares-anunciados-ha/feed.geojson, about every 6 hours. The request is a plain download with no identifier, no location and no account; like any web request it reaches the hosting provider (GitHub Pages) with your IP address.

On Android, the Mapa tab also loads OpenStreetMap map tiles from https://tile.openstreetmap.org/. Mapa is the first tab. Once the app knows your position, it centres the map there, so the tiles show the area around you. Those requests carry the map area and your IP address, as any map does, and no identifier and no account. The OpenStreetMap Foundation's privacy policy covers them.

## What stays on your phone

- The radar list and the time it was downloaded.
- A log of the app's own events, so the Estado screen can tell whether the warning chain works. Alert rows in it include the position where each warning fired. The app never uploads the log. You can export it yourself from Ajustes on iPhone or from Estado on Android. The exported file contains those alert positions, so they leave the phone only if you share it. Deleting the app deletes the log.
- The place where the phone last stopped, so the app notices when you leave it. On Android also the last position of a drive in progress, so the drive continues if Android restarts the app.
- Your settings (voice, warnings on or off).

The radar list and the log are left out of iCloud backups on iPhone and out of backups and device transfer on Android; the app can download the list again.

## What we do not do

- No account, sign-in or registration.
- No advertising, no analytics, no crash-reporting service, no tracking across apps or websites.
- No sale or sharing of data with anyone.

## Contact

Open an issue at https://github.com/GeiserX/radares-anunciados/issues, or report privately through https://github.com/GeiserX/radares-anunciados/security/advisories/new.

Last updated: December 2026.
