# Joulelet

Joulelet is a free, open-source menu bar battery utility for Mac notebooks (macOS 14 or later, Apple silicon and Intel). It shows battery level, charging status, power modes, estimated time remaining, and seven days of battery and screen history right from your menu bar, with zero telemetry and no privileged background helper.

## Download

Grab the latest ready-to-use disk image from [Releases](https://github.com/dmitriymladinov/Joulelet/releases/latest):

- **Apple silicon (M1, M2, M3, M4, M5):** [Download Joulelet-1.6.2-Apple-Silicon.dmg](https://github.com/dmitriymladinov/Joulelet/releases/download/v1.6.2/Joulelet-1.6.2-Apple-Silicon.dmg)
- **Intel Mac:** [Download Joulelet-1.6.2-Intel.dmg](https://github.com/dmitriymladinov/Joulelet/releases/download/v1.6.2/Joulelet-1.6.2-Intel.dmg)

Open the DMG, drag **Joulelet** to **Applications**, and launch it. Launch at Login is enabled automatically on first run and can be toggled anytime from the panel.

> [!NOTE]
> **First launch (macOS Gatekeeper):** Joulelet is free and currently ad-hoc signed (not notarized with a paid Apple Developer ID). If macOS blocks the first launch:
> 1. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to Joulelet.
> 2. If macOS says the app is "damaged and can't be opened", remove the download quarantine attribute in Terminal and open it again:
>    ```bash
>    xattr -cr /Applications/Joulelet.app
>    ```
> You can also build Joulelet yourself from source below.

## Screenshots

![Battery panel](docs/screenshots/01-battery-panel.jpg)

![7-day battery and screen history](docs/screenshots/02-weekly-charts.jpg)

![Hourly battery level and screen time](docs/screenshots/03-hourly-details.jpg)

## Using Joulelet

- Choose whether to show the percentage inside the battery, beside it, or hide it completely.
- Toggle Launch at Login or quit the app using the circular buttons in the bottom-right corner.
- Open the charts tab and click the selected day (or double-click or force-click any day) for hourly screen time and battery levels at 15-minute intervals. Use the week button to return.
- Power controls depend on the hardware. A change may require administrator approval. Joulelet does not install a privileged helper.
- The app follows macOS language preferences. It includes English, Russian, Simplified Chinese, Japanese, Korean, Hindi, German, French, Spanish, and Brazilian Portuguese.

## Data and compatibility

Battery updates use IOKit notifications. Usage charts read the local PowerLog database in read-only mode. Its availability and schema vary across macOS releases. Missing data can leave individual graphs or the entire history unavailable. The app does not upload usage data. Process percentages are estimates based on CPU activity, not a measurement of each app’s share of battery drain.

On macOS 27, AppKit owns the menu bar highlight. The panel opens immediately at full size without fade or resize animations. Glass is used on compatible systems with transparency enabled.

## Build from source

Build Joulelet from source on a Mac with the macOS 27 SDK, Swift 6.4, Python 3, and Xcode command line tools:

```bash
git clone https://github.com/dmitriymladinov/Joulelet.git
cd Joulelet
./build.sh
```

`./build.sh` builds for your current Mac architecture (`arm64` or `x86_64`). You can also pass `arm64`, `x86_64`, or `all` to build a specific disk image or both.

The first build installs two Python packages in a local virtual environment for the disk image layout. The app itself does not need Python.

## Development

Run the interface, localization, chart, and single-instance tests, then verify the disk image from the build step:

```bash
CHECK_LEGACY=1 ./tests/run.sh
./tests/verify-dmg.sh
```

Pass `arm64`, `x86_64`, or `all` to `./tests/verify-dmg.sh`, and `arm64` or `x86_64` to `./tests/run.sh` (running `x86_64` tests on Apple silicon requires Rosetta 2).

The legacy checks exercise the older visual style on the current Mac. They do not replace testing on earlier macOS releases.

The build creates `dist/Joulelet.app` (or `dist/intel/Joulelet.app` for Intel) and a versioned DMG with an ad hoc signed app. To sign and notarize a release with an Apple Developer account, set `DEVELOPER_ID` to your Developer ID Application identity in Keychain and `NOTARY_PROFILE` to your `notarytool` profile.

## Support Joulelet

Joulelet is free. Sponsorship is optional and unlocks no extra features. When the **Sponsor** button is available, you can use it to support development through GitHub Sponsors.

Bug reports and translation fixes are welcome. Please remove personal information from screenshots and logs before sharing them in [Issues](https://github.com/dmitriymladinov/Joulelet/issues).

## License

[MIT](LICENSE) © 2026 dmitriymladinov
