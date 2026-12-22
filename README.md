# Joulelet

Joulelet is a free menu bar utility for Mac notebooks. It shows battery level, charging status, estimated time remaining and seven days of battery and screen history. It requires a Mac with Apple silicon and macOS 14 or later.

## Quick start

Build Joulelet from source on a Mac with the macOS 27 SDK, Swift 6.4, Python 3 and Xcode command line tools.

```bash
git clone https://github.com/dmitriymladinov/Joulelet.git
cd Joulelet
./build.sh
```

The first build installs two Python packages in a local virtual environment for the disk image layout. The app itself does not need Python.

Open the generated DMG and drag Joulelet to Applications. Launch it and look for the battery in your menu bar. If you used ClassicBattery, quit it before switching. Your percentage preference carries over. Check Login Items if you used to launch ClassicBattery at sign-in.

## Using Joulelet

- Choose whether to show the percentage inside the battery, beside it or nowhere.
- Open the charts tab and double-click or force-click a day for hourly screen time and battery levels at 15-minute intervals. Use the week button to return.
- Power controls depend on the hardware. A change may require administrator approval. Joulelet does not install a privileged helper.
- The app follows macOS language preferences. It includes English, Russian, Simplified Chinese, Japanese, Korean, Hindi, German, French, Spanish and Brazilian Portuguese. English is the fallback.

## Data and compatibility

Battery updates use IOKit notifications. Usage charts read the local PowerLog database in read-only mode. Its availability and schema vary across macOS releases. Missing data can leave individual graphs or the entire history unavailable. The app does not upload usage data. Process percentages are estimates based on CPU activity, not a measurement of each app’s share of battery drain.

On macOS 27, AppKit owns the menu bar highlight. Joulelet starts opening the panel when the system starts its menu session. On older releases the panel and highlight share an animation. Glass is used on compatible systems with transparency enabled. Reduce Motion disables the panel fade.

## Development

Run the interface, localization, chart and single-instance tests, then verify the disk image from the build step.

```bash
CHECK_LEGACY=1 ./tests/run.sh
./tests/verify-dmg.sh
```

The legacy checks exercise the older visual style on the current Mac. They do not replace testing on earlier macOS releases.

The build creates `dist/Joulelet.app` and a versioned DMG with an ad hoc signed app. Gatekeeper may block downloaded copies. To sign a release, set `DEVELOPER_ID` to your Developer ID Application identity in Keychain. Setting `NOTARY_PROFILE` as well submits the signed DMG to Apple and staples the ticket.

## Support Joulelet

Joulelet is free. Sponsorship is optional and unlocks no extra features. When the **Sponsor** button is available, you can use it to support development through GitHub Sponsors.

Bug reports and translation fixes are welcome. Please remove personal information from screenshots and logs before sharing them in [Issues](https://github.com/dmitriymladinov/Joulelet/issues).

## License

[MIT](LICENSE) © 2026 dmitriymladinov
