# Netfix

![Netfix: finds out why your internet or your device isn't working properly, and fixes it.](macOS/assets/netfix-thumbnail.png)

Netfix is a free app for your home Mac or Windows PC. It finds out why your internet or your computer isn't working
properly, and fixes it, often with one click.

**Everything stays on your computer.** Netfix looks only at your computer and your home network. It never contacts a
server on the internet, sends nothing about you anywhere, uses no AI, and needs no account.

**To install it, follow [SETUP.md](SETUP.md).** You need macOS 14 or later, or Windows 10 or 11.

## Using Netfix

1. Open Netfix and click **Check My Device**. It takes about 15 seconds.
2. Netfix shows what's wrong, most important first, like "Your Wi‑Fi signal is weak".
3. Click the fix next to it, like **Restart Wi‑Fi**. If only a person can fix it, Netfix shows a few short steps.

To check one thing, click **Custom scans**: **Performance**, **Network**, **Hardware**, or **Sound, camera & Bluetooth**.

### What it checks

| Area | Examples |
|---|---|
| Your connection | Wi‑Fi on and joined, signal strength, a crowded Wi‑Fi channel, network cables, phone hotspots |
| Your router | Whether it answers, your computer's address and settings, website lookups, proxy settings, VPNs |
| Your computer | Apps using a lot of the processor, memory or internet; storage; heat; monitors and docks; battery and charger; printers |
| Sound, camera & Bluetooth | Muted or wrong speakers and microphones, blocked cameras, headphones that keep disconnecting |

The Mac app does the most. The Windows app has the main checks and fixes, but not yet settings, notifications,
monitors and docks, or the one-minute connection test.

### What it changes

- **Nothing without your click.** Checks only read information.
- Fixes that quit an app or change settings ask you first.
- Fixes that need a password use your computer's own password prompt. Netfix never sees your password.
- **Fix problems automatically** (Mac: Settings → General) is off unless you turn it on, and runs only safe fixes.

**Still stuck?** **Create a diagnostic report** saves a text file to your Desktop, to show to whoever helps you. It has
no passwords, but it does have your computer's name, serial number and network details, so share it only with someone
you trust.

## The `netfix` command

The same checks also work in Terminal. The command only looks; it never changes anything.

```bash
netfix check
netfix --help
```

The report format is in [CLI/docs/CLI-Convention.md](CLI/docs/CLI-Convention.md).

## For developers

```bash
swift build                      # debug build
./macOS/scripts/test.sh          # run the tests
./macOS/scripts/build-app.sh     # build/Netfix.app
./macOS/scripts/build-pkg.sh     # build/Netfix-Installer.pkg
```

| Path | What's there |
|---|---|
| `CLI` | The `netfix` command line and report format, shared by Mac and Windows |
| `macOS` | The Mac app (SwiftUI), its tests, scripts and icon |
| `Windows` | The Windows app (C# WPF), its `netfix.exe`, tests and scripts |

Windows Netfix builds on Windows only (`Windows/scripts/build.ps1`), or with the **Windows** GitHub workflow. Rules for
contributors are in [CLAUDE.md](CLAUDE.md).
