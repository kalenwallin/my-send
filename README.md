![MySend cover art](.github/readme/cover.png)

# MySend

Send files between your phone and your Mac over Tailscale. Pick a device and the files go straight to it. There is no account, no upload and no size limit.

![MySend screenshots](.github/readme/screenshots.png)

## How it works

- Every device listens at port 3031 on its Tailscale address, and nowhere else. Tailscale encrypts the traffic.
- The Mac app sits in the menu bar. It asks Tailscale for your other devices and finds the ones running MySend.
- The Android app is built with Expo. A Kotlin module sends and receives, also while the app is closed.
- The `mysend` command does the same from a terminal or a script, so coding agents can use it too.
- If the connection drops, a transfer continues where it stopped. It gives up after two to three minutes without a connection.
- Files keep their names, and nothing is ever replaced. They only show up once all of them have arrived.

Files are saved to **Downloads** on a Mac, and to **Downloads/MySend** on Android.

### Who can send to you

- **Mac:** devices signed in to the same Tailscale account as the Mac. Nothing to set up.
- **Android:** a Mac you tapped **Allow** for, and the devices on its account. The phone can't look up accounts itself, so you allow the first Mac once.

A device is recognized by its Tailscale address, which other devices on the network can't fake. Tagged devices and devices shared from other accounts are ignored.

## Set up

You need Tailscale on every device, plus Xcode, Node 24, JDK 17 and the Android SDK to build. Run from the project root.

```sh
mac/build.sh
```

This installs MySend in /Applications, opens it at login, and links the command to `~/.local/bin/mysend`. It signs with your Apple Development certificate if there is one. If you have several, put `SIGN_IDENTITY=<hash>` in `mac/signing.local`.

Then build the Android app for an ARM64 phone and install it over USB. MySend needs Android 10 or newer.

```sh
cd mobile
npm ci
npx expo prebuild --platform android --no-install
cd android
NODE_ENV=production ./gradlew assembleRelease
adb install -r app/build/outputs/apk/release/app-release.apk
```

The release build uses a debug signing key. Use your own signing configuration for distribution. Expo Go can't run the app because of the Kotlin module.

Open MySend on the phone. Your Mac appears within half a minute. Tap **Allow**, then **Allow in background** so files arrive while the phone is locked. **Hide notification** opens the setting that turns off the permanent "Ready to receive files" notification.

## Send files

**From a Mac**, any of these:

- Drag files onto the menu bar icon, then drop them on a device.
- Click a device in the menu bar and choose files or folders.
- Right-click files in Finder and choose **Send with MySend**, under Services or Quick Actions.
- Run `open -a MySend photo.jpg`, then pick a device.

**From Android**, tap a device and choose files, or share files to MySend from another app. Folders can be sent from a Mac but not from Android.

To remove a device from the phone, hold it and choose **Forget**.

### Command line

```sh
mysend app-release.apk --to s22      # part of the name is enough
mysend ~/Pictures/Trip notes.txt     # --to is optional if only one device is online
mysend devices                       # who can receive right now
mysend received                      # what arrived on this Mac
mysend wait --timeout 60             # wait for the next files, then print their paths
```

`mysend` returns once the other device has saved everything. Add `--json` to any command for output that is easy to parse:

```json
{"bytes":48300000,"files":1,"seconds":2.4,"sent":["/Users/me/app-release.apk"],"to":"Galaxy S22 Ultra"}
```

The exit code is 0 when it worked, 1 when something went wrong, 2 when the command wasn't understood, and 130 after Ctrl-C. Errors are printed as `{"error": "..."}` with `--json`. Run `mysend --help` for the rest.

Sending doesn't need the Mac app to be open. `received` and `wait` show what the app receives, so they do.

## Development

The transfer tests run the built Mac app and command in a temporary folder and connect simulated devices to them.

```sh
mac/build.sh --no-install
node --test test/transfer.test.mjs
(cd mobile && npm run check)
(cd mobile/android && ./gradlew :send:testDebugUnitTest)
```

After changing `mobile/logo.svg`, run `mobile/render-icons.sh`.

### Protocol

Messages are lines of JSON over TCP. A sender opens a connection and writes:

```json
{"type":"send","id":"<uuid>","name":"MacBook Pro","files":[{"path":"Trip/1.jpg","size":4100000}]}
```

The receiver answers `{"type":"ready","file":0,"offset":0}`, the sender writes the contents of all files from that point on, and the receiver answers `{"type":"done"}`. To resume, the sender connects again with the same `id`. Either side can send `cancel` or `error` to stop.

## License

[MIT](LICENSE)

MySend replaces my use of [Blip](https://blip.net). It shares no code with it.
