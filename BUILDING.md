# Building Murmur

You need an Apple silicon Mac with macOS 15 or later, Xcode with Swift 6.2 or later, Git and CMake (`brew install cmake`).

## Local build

```bash
make local
open ~/Downloads/Murmur.app
```

This builds `whisper.xcframework` in `~/Murmur-Dependencies` once, then a Release build in `.local-build`, and copies `Murmur.app` to `~/Downloads`. Later builds are incremental.

### Signing

macOS ties privacy permissions to the signature. Ad-hoc builds ask for them again after every rebuild, so use a stable identity if you build often. `make local` picks the first match:

1. `LOCAL_CODESIGN_IDENTITY="<SHA or name>"`, if you pass it (`-` forces ad-hoc)
2. a self-signed code signing certificate named `Murmur Local Signer`, which you can create in Keychain Access
3. your Apple Development identity, if there is exactly one
4. ad-hoc signing

If you change the identity, System Settings still shows the old permission as on, but macOS refuses it. Turn Murmur off and on again there, or remove it with − and add it back. This is needed once per change of identity.

### Your own bundle ID

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

`Local.xcconfig` is git-ignored. The bundle ID also names the data folder in `~/Library/Application Support`, so changing it later starts with empty history and settings. If you run the server, point `MURMUR_DICT_DB` at the new folder.

## Xcode

```bash
make setup
open Murmur.xcodeproj
```

Run the `Murmur` scheme. Debug builds are called `Murmur Dev` and have their own bundle ID, so they can sit next to a Release build. Set `DEVELOPMENT_TEAM` in `Config/Local.xcconfig` to sign them.

## Tests

```bash
xcodebuild test -project Murmur.xcodeproj -scheme Murmur -destination 'platform=macOS' -skipMacroValidation -skipPackagePluginValidation \
  -xcconfig LocalBuild.xcconfig CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS="$PWD/Murmur/Murmur.local.entitlements"
cd server && .venv/bin/pip install -r requirements-dev.txt && .venv/bin/python -m pytest
```

`make help` lists the other commands.
