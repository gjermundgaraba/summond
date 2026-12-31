# Summond

Summond is a macOS app and background agent that summons app windows from a
global shortcut: it opens, focuses, or moves a target app's windows onto your
current Space. Summond edits shortcuts, the LaunchAgent intercepts
key events, and an optional menu bar item shows agent health.

![Summond configured with example shortcuts for Safari and Terminal](docs/images/summond-overview.png)

![Adding a new shortcut and choosing its window behavior](docs/images/summond-add-shortcut.gif)

## Status

Summond is at its first release (1.0) and under active development. Every push
to `main` and every pull request runs `make lint`, `make core-test`, and
`make app-test` on GitHub Actions (`.github/workflows/ci.yml`). The GUI and
VM-only suites (`make test-tart`, `make smoke-tart`) are maintainer-run and not
part of CI.

## Requirements

- macOS 26.0+
- Xcode 26+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.45+
- An Apple Development signing identity in the keychain for `make install-local`
  and `make release-local` (create one in Xcode > Settings > Accounts)
- [Tart](https://tart.run/) for `make test-tart` and `make smoke-tart`
- Accessibility permission for the `Summond` or `Summond Local` entry that
  represents the bundled agent
- Login Items approval for the bundled LaunchAgent when macOS asks for it

## Install

Download the latest signed and notarized release from
[GitHub Releases](https://github.com/gjermundgaraba/summond/releases/latest).
Published release builds are Developer ID signed and notarized. Building from
source (below) produces local artifacts that are not notarized unless you run
the full release flow yourself.

1. Drag `Summond.app` to `/Applications`.
2. Open `Summond.app`.
3. Click **Enable Service**.
4. If the service shows **Requires Approval**, open System Settings > General >
   Login Items & Extensions and approve Summond.
5. Grant Accessibility permission to the `Summond` helper entry in System
   Settings > Privacy & Security > Accessibility.

The app installs its service from inside the bundle with `SMAppService`. The
agent runs only in your Aqua login session.

## Uninstall

1. Open Summond Settings > General.
2. Click **Prepare to Uninstall…**.
3. Optionally select **Delete saved shortcuts and settings**. Leave it unselected
   if you want a future installation to restore your configuration.
4. Click **Prepare and Quit**.
5. Finder reveals `Summond.app`; move it to the Trash.

Preparing to uninstall unregisters the background service and optional menu bar
item before Summond quits. Deleting saved data removes Summond's local
configuration and preferences. The Accessibility permission is managed
separately by macOS and is not changed by this action.

## Privacy

Summond registers configured shortcuts as system hot keys; macOS delivers only
those combos to the LaunchAgent, which never observes other keystrokes. It does
not send telemetry, analytics, or keystroke data anywhere, and it makes no
network requests for its core behavior. Only registered shortcuts are consumed;
all other key events never reach Summond. Normal logs record operational
events; verbose logging (optional) adds more detail for debugging and may
include shortcut-related information in the unified system log. Configuration
is stored locally at `~/Library/Application Support/Summond/configuration.json`.

## Configure Shortcuts

Use the shortcuts list in `Summond.app` to add, edit, or delete shortcuts.
You can search installed apps or choose a `.app` bundle manually. The shortcut
recorder accepts supported keys with optional modifiers. Function and navigation
keys may be used without modifiers; literal keys require Command, Option, or
Control so shortcuts cannot silently shadow normal typing.

Supported modifiers:

- `command`
- `shift`
- `option`
- `control`

Representative supported keys include letters, numbers, function keys
`f1`-`f20`, arrows, `home`, `end`, `pageup`, `pagedown`, `space`, `tab`,
`return`, `escape`, `delete`, and common punctuation.

### Shortcut Behaviors

**Switch to It** performs a normal app launch or activation.

**New Window** prefers a window on the current Space, detected via
runtime-resolved private SkyLight queries. If the app is running but has no
window on the current Space, Summond asks the Dock menu for the item whose
keyboard equivalent is Command-N (the conventional "New Window" shortcut),
waits for a window on the current Space, and then activates the app. Apps that
do not expose that Dock menu shortcut fall back to activation only. If Dock
menu access, window creation, or activation fails, the shortcut is still
consumed and the failure is logged.

**Move Here** brings existing windows to the current Space when possible. It uses
private SkyLight window-server functions because macOS has no public API for
moving another app's windows between Spaces. On supported macOS 26+ systems,
this uses the bridged window-management path that works without disabling SIP.
If the underlying functions disappear in a future macOS release, the move is
logged as a non-fatal failure.

### Window Managers

Window managers that arrange windows inside native Spaces (yabai, Amethyst,
Rectangle) need nothing special. While
[Spaceman](https://github.com/anomalyco/spaceman) is tiling, Summond treats
Spaceman's workspace on the current display as "the current Space": **New
Window** opens a window there when the app has none on it, and **Move Here**
asks Spaceman to move the app's windows to it. When Spaceman is paused or not
running, Summond uses native Spaces again. See
[ARCHITECTURE.md](ARCHITECTURE.md#workspace-backends).

## Menu Bar Item

Enable the menu bar item from Summond. It is installed as the
bundled login item `SummondStatus.app` and shows agent reachability,
Accessibility, shortcut listener, and configuration state. Its
menu opens Summond and offers a contextual recovery action when attention is
needed.

## Troubleshooting

If the service shows **Requires Approval**, approve Summond in System Settings >
General > Login Items & Extensions.

If macOS revokes Accessibility trust after rebuilding or re-signing, reset the
affected flavor and grant permission again:

```bash
# Published app
tccutil reset Accessibility net.garaba.summond.agent

# Local development app
tccutil reset Accessibility net.garaba.summond.local.agent
```

Stream Summond logs:

```bash
log stream --predicate 'subsystem == "net.garaba.summond"'
```

Use `net.garaba.summond.local` for Summond Local logs.

Useful local build checks:

```bash
make project
make build
make test
```

## Build From Source

Show the available build, test, lint, and packaging commands:

```bash
make help
```

Generate the Xcode project:

```bash
make project
```

Build the Debug app:

```bash
make build
```

Run the host unit test suite:

```bash
make test
```

Run unit and UI tests in a clean disposable Tart VM:

```bash
make test-tart
```

The XCUITest UI suite is intended to run via `make test-tart`, is excluded from
host `make test`, and can be forced on a host with `ALLOW_HOST_UITESTS=1`.
`make test-tart` clones a disposable VM from a
reusable base named `summond-macos-tahoe-xcodegen-base` (created automatically by
`scripts/tart-ensure-base.sh` if missing) and runs `make test ui-test` there. Use
`BASE_VM=<name>` to choose a different prepared base, or
`SUMMOND_TART_SOURCE_IMAGE=<image>` when creating the base VM. `make smoke-tart`
separately runs only the unattended launchctl/mach-service smoke.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full coverage boundary, including
which scene-layer behaviors remain manual-test-only.

Run only Core package tests or only Xcode app tests:

```bash
make core-test
make app-test
```

Run formatting checks:

```bash
make lint
```

Build and install the isolated development app:

```bash
make install-local
```

This installs `/Applications/Summond Local.app`. It uses separate bundle IDs,
services, URL scheme, preferences, Accessibility permission, logs, and
`~/Library/Application Support/Summond Local/` configuration, so it can coexist
with the published app. Remove only the development app with:

```bash
make uninstall-local
```

Create the same local artifacts without installing them:

```bash
make release-local
```

The signed app, zip, and drag-install DMG are written to `dist/local/` without
notarization. Local builds automatically use the available Apple Development
identity and its team. If the keychain contains more than one, set
`SIGNING_IDENTITY` to the desired certificate name or SHA-1 hash; `TEAM_ID` is
derived from that exact certificate unless explicitly set.

Create Developer ID artifacts and submit them for notarization:

```bash
TEAM_ID=ABCDEFGHIJ \
NOTARY_PROFILE=summond-notary \
MARKETING_VERSION=1.1 \
CURRENT_PROJECT_VERSION=2 \
SIGNING_IDENTITY="Developer ID Application: Your Name (ABCDEFGHIJ)" \
make release
```

The full release signs the app and DMG, submits the DMG to Apple's notary
service, staples both tickets, and creates `Summond.zip` from the stapled app.

### CI Releases

`.github/workflows/release.yml` runs the same `make release` path for version
tags such as `v1.1`, then publishes `Summond.dmg`, `Summond.zip`, and
`SHA256SUMS` to GitHub Releases.

Before publishing, maintainers can run the workflow manually from the Actions
tab. A manual run signs and notarizes the same artifacts, then uploads them as a
seven-day workflow artifact without creating a tag or GitHub Release. Manual
runs must use `main` and require approval from the `release` environment's
reviewer.

1. Create a protected GitHub environment named `release`. Allow deployments
   from `main` and tags matching `v*`, and add a required reviewer before
   storing credentials.
2. Add environment variable `APPLE_TEAM_ID` with the 10-character Developer
   Team ID.
3. Add these environment secrets:

   | Secret | Value |
   | --- | --- |
   | `DEVELOPER_ID_P12_BASE64` | Base64 of the exported Developer ID Application certificate and private key (`.p12`) |
   | `DEVELOPER_ID_P12_PASSWORD` | Password used when exporting the `.p12` |
   | `APPLE_API_KEY_P8_BASE64` | Base64 of an App Store Connect team API key (`.p8`) |
   | `APPLE_API_KEY_ID` | API key ID |
   | `APPLE_API_ISSUER_ID` | API issuer UUID |

4. Push a version tag after CI passes:

   ```bash
   git tag -a v1.1 -m "Summond 1.1"
   git push origin v1.1
   ```

Use a team App Store Connect API key; individual API keys cannot authenticate
`notarytool`. The workflow imports credentials into a temporary keychain and
deletes it after the release job.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the bundle layout, XPC boundary,
storage format, and release signing flow.

## Private API Limitation

Summond resolves private SkyLight window-server functions at runtime. **New
Window** uses them for current-Space membership queries; **Move Here** uses them
for membership and for moving windows between Spaces. **Switch to It** uses only
public APIs. macOS does not officially support these SkyLight entry points, and a
future release can break them without warning. Summond degrades to a logged,
non-fatal failure when they are unavailable. See
[`Core/Sources/SummondCore/SpaceMover.swift`](Core/Sources/SummondCore/SpaceMover.swift)
and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for the setup
and the checks CI runs, and [SECURITY.md](SECURITY.md) to report vulnerabilities.

## License

Summond is released under the [MIT License](LICENSE). Third-party notices are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
