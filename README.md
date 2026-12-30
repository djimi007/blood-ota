# blood-ota

Signed over-the-air updates for apps written in [Blood](https://github.com/anomalyco/blood): change your code,
sign it, upload two files, and installed apps run the new version. If the new version crashes, they go back.

This is an independent project, not part of Blood.

| Platform | Piece to use | What an update replaces | Tested on |
|---|---|---|---|
| Android arm64 | [`android/`](android/blood/ota/Updates.java), one Java file | the app's Blood library | Android 14 emulator, by hand |
| Linux x64, arm64 (glibc, musl) | [`desktop/`](desktop), a Blood package | the program | CI |
| macOS arm64, x64 | [`desktop/`](desktop) | the program | CI (x64 on a real Intel Mac) |
| Windows x64, arm64 | [`desktop/`](desktop) | the program | CI |
| Web (`wasm32-unknown`) | [`web/ota.js`](web/ota.js), one JavaScript file | the `.wasm` file | CI, in Chrome |
| iOS, tvOS, watchOS, visionOS, Mac Catalyst | none | | not possible, see below |
| WASI | none | | the program that hosts the module has to replace it |

**Apple's app platforms** only run code that was signed together with the app, and Blood builds a static library
for them. No add-on can change that; use TestFlight and the App Store.

## How it works

- The app looks for `<target>.txt` at your address, checks its signature, and downloads the new build it names.
- The new build runs from the next start. The running one is never changed.
- **Signed:** the app holds only your public key (ECDSA P-256) and refuses anything signed by another. The signature
  covers the target, app, version, build and SHA-256 of the file.
- **No downgrades:** only builds newer than the running one are accepted.
- **Rollback:** an update that fails twice before it proves that it works is dropped, and not downloaded again. The
  app then runs the build it was installed with.
- One key and one folder serve all platforms.

## Set up

You need `bash` and `openssl` (on Windows: Git Bash or WSL) and any HTTPS file hosting.

1. Copy `ota.sh` and `.env.example` into your app's folder.
2. Make **your own** key. This creates `.env`; fill in the other settings there.

   ```sh
   echo .env >> .gitignore
   bash ota.sh key
   ```

3. Follow the part for your platform.

### Linux, macOS and Windows

Add the package, its dependency and their access to your `package.blood`, then run `blood pkg lock`:

```blood
deps: [
    Dep {
        name: "ota"
        source: .Git { url: "https://github.com/djimi007/blood-ota", tag: "v0.1.0", path: "desktop" }
        caps: [.Clock, .Env, .Fs, .Process]
    }
]
grants: [
    Grant { via: ["ota", "tls"], source: .Blood, caps: [.Fs] }
]
```

Before each build, write the settings into your source, here for a program in the namespace `app`:

```sh
bash ota.sh config linux-x64 settings.blood app
```

Then in `main`:

```blood
pub fn main() {
    provide { std.sys.Host } {
        let s = ota_settings()
        ota.start(s) // first: runs the stored update instead, if there is one
        // ... start your program ...
        ota.healthy(s) // it works
        let found = ota.check(s) // downloads; at most once an hour
    }
}
```

- `start` runs the update as a child process with the same arguments, input and output, and exits with its exit code.
- Until an update has called `healthy` or exited with 0 once, any other exit counts as a failure.
- `check` waits for the download, so call it at the end or from a background task. `check_now` has no hourly limit.
- Downloads use the system's `curl`, which Windows 10+, macOS and most Linux systems have.
- Updates are stored in `~/.local/state/<app>/ota` (`$XDG_STATE_HOME`), or `%LOCALAPPDATA%\<app>\ota` on Windows.
- **Intel Mac builds under Rosetta** (on an Apple silicon Mac): with Blood 0.0.28 the signature check refuses valid
  updates there, although the same program works on a real Intel Mac. Ship an arm64 build for those Macs, or build with
  `BLOOD_CPU=generic`, which works on both.
- An update runs from that folder. A program that needs files beside itself, or a macOS `.app` bundle, has to find
  its files another way.

### Android

1. Copy `android/blood/ota/Updates.java` into your Java sources, in the folder `blood/ota`.
2. Add `<uses-permission android:name="android.permission.INTERNET" />` to the manifest. In `.env`, `OTA_APP` must be
   the package name and `OTA_VERSION` the `android:versionCode`.
3. In each activity, replace `System.loadLibrary("app")`, including any `static { }` block that calls it:

   ```java
   @Override protected void onCreate(Bundle state) {
       super.onCreate(state);
       Updates.load(this, "app"); // libapp.so; before creating the BloodView
       // ...
   }
   @Override protected void onStart() { super.onStart(); Updates.onStart(this); }
   @Override protected void onStop() { super.onStop(); Updates.onStop(this); }
   ```

4. Before each APK build, run `bash ota.sh config android <assets folder>`, and make sure the build packages it.

An update counts as working after 5 seconds, or once the app goes to the background. When one is waiting and the app
is in the background, its process ends so that the next open is the new version. Needs Android 9 or newer.

**Google Play does not allow apps to download native code.** Use this for apps you share yourself.

### Web

Copy `web/ota.js` next to your page and run `bash ota.sh config web ota-config.js` before each deploy:

```js
import config from './ota-config.js'
import { load, healthy, check } from './ota.js'

const bytes = await load(config, './app.wasm') // for WebAssembly.instantiate or Blood's openWindow
// ... start your program ...
healthy(config) // it works; an update that starts twice without this is dropped
check(config)   // in the background; at most once an hour
```

Needs HTTPS or localhost. If updates are on another domain, it must allow yours (CORS).

## Ship an update

```sh
# build your program as usual, then:
bash ota.sh sign linux-x64 build/app
```

Upload the new file from `OTA_OUT` to `OTA_URL`, then `linux-x64.txt` after it. Targets: `android-arm64`, `linux-x64`,
`linux-arm64`, `macos-arm64`, `macos-x64`, `windows-x64`, `windows-arm64`, `web`. A musl build uses the same `linux-`
target.

Raise `OTA_VERSION` when an update is not enough and you ship a full release, for example after changing Java code or
files next to the program. Updates for another version are ignored.

## Keep it safe

- **`.env` holds your private key.** Never commit, upload or serve it. Upload only the files in `OTA_OUT`.
- Back it up. If you lose it, installed apps need a full release to get updates again. If it leaks, make a new key
  and ship a full release at once.
- In CI, store `OTA_PRIVATE_KEY` as a secret with the same name. Environment variables win over `.env`.
- New versions must read data saved by old ones, and the other way round after a rollback.
- This has had no independent security audit. On desktop, the signature check uses Blood's `tls` package, whose
  authors call it early pre-alpha and unaudited; Android and web use the system's own cryptography.
- An update that hangs without crashing is not detected on desktop.

## Tests

```sh
bash tests/script.sh             # the key and settings
blood pkg lock
bash tests/desktop.sh linux-x64  # a real program through every case; use your own target
node tests/web.mjs               # a real page in Chrome
```

## License

[MIT](LICENSE)
