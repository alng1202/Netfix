# Set up Netfix

Netfix finds out why your internet or your computer isn't working properly, and fixes it.

- [Mac: install the app](#mac-install-the-app)
- [Windows: install the app](#windows-install-the-app)
- [Mac: use the command line](#mac-use-the-command-line)
- [Windows: use the command line](#windows-use-the-command-line)
- [Check another computer (SSH)](#check-another-computer-ssh)
- [If something goes wrong](#if-something-goes-wrong)

**Before you start:** you need a free GitHub account, and must be signed in, to download Netfix.

## Mac: install the app

You need macOS 14 or later, and an administrator password.

**1. Download it**

1. Open the [Mac builds page](https://github.com/alng1202/Netfix/actions/workflows/mac.yml?query=branch%3Amain+is%3Asuccess).
2. Click the build at the top of the list.
3. Scroll down to **Artifacts** and click **Netfix-Mac-Installer**.
4. Double-click the downloaded file if it's a .zip. You get **Netfix-Installer.pkg**.

**2. Install it**

1. Double-click **Netfix-Installer.pkg**.
2. If macOS blocks it, close the message. Open **System Settings → Privacy & Security**, scroll down, and click
   **Open Anyway**.
3. Follow the installer and enter your password.

**3. Open it**

1. Open **Netfix** from your Applications folder.
2. Netfix asks for two permissions. Click **Continue**, then allow both. (Location is only used to show your Wi‑Fi's name.)
3. Click **Check My Device**.

**Update:** download and install again. Your settings stay.

**Remove:** in Netfix, open **Settings → General** and click **Uninstall Netfix…**.

## Windows: install the app

You need Windows 10 or 11 (64-bit), and an administrator account.

**1. Download it**

1. Open the [Windows builds page](https://github.com/alng1202/Netfix/actions/workflows/windows.yml?query=branch%3Amain+is%3Asuccess).
2. Click the build at the top of the list.
3. Scroll down to **Artifacts** and click **Netfix-Windows**.
4. Right-click the downloaded file, choose **Extract All**, and click **Extract**.
5. If the new folder holds another **Netfix-Windows.zip**, extract that one the same way.

You're done when you see a folder with **install.ps1**, **NetfixApp.exe** and **netfix.exe** in it.

**2. Install it**

1. In that folder, right-click **install.ps1** and choose **Copy as path**.
2. Right-click the **Start** button and choose **Terminal (Admin)** or **Windows PowerShell (Admin)**. Click **Yes**.
3. Type the line below, but paste your copied path in place of the last part. Press Enter.

```powershell
powershell -ExecutionPolicy Bypass -File "C:\path\to\install.ps1"
```

**3. Open it**

1. Open **Start**, type **Netfix**, and open it.
2. Click **Check My Device**.

**Update:** download and install again.

**Remove:** open **Terminal (Admin)** and run:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Program Files\Netfix\uninstall.ps1"
```

## Mac: use the command line

The `netfix` command comes with the installer above. There is nothing else to install.

1. Press **⌘ Space**, type **Terminal**, and press Return.
2. Run a check:

```bash
netfix check
```

## Windows: use the command line

The `netfix` command comes with the Windows app above. There is nothing else to install.

1. Open a **new** Terminal or PowerShell window. (One that was already open won't find `netfix`.)
2. Run a check:

```powershell
netfix check
```

## Commands to know

These are the same on Mac and Windows. `netfix` only looks: it never changes anything. To fix a problem, open the app.

| Type this | To see |
|---|---|
| `netfix check` | What's wrong with this computer and its network |
| `netfix check --scope network` | Only the network |
| `netfix device-info` | Name, model, serial number, IP and MAC addresses |
| `netfix network-info` | Wi‑Fi, router and VPN details |
| `netfix connection-test` | Whether the connection to the router drops, over one minute |
| `netfix printers` | Printers, and whether they answer |
| `netfix --help` | Every command |

Two useful extras:

- `--save` also keeps the report as files, in the **Netfix** folder in your home folder. Files older than 90 days are deleted.
- `--print json` prints the report for programs. The full format is in
  [CLI/docs/CLI-Convention.md](CLI/docs/CLI-Convention.md).

## Check another computer (SSH)

For checking another computer in your home. Netfix must be installed on the other computer, and you need an account on it.

**Turn on SSH, once, on the computer you want to check**

- **Mac:** open **System Settings → General → Sharing** and turn on **Remote Login**.
- **Windows:** open **Terminal (Admin)** and run these three lines:

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
```

```powershell
Set-Service sshd -StartupType Automatic
```

```powershell
Restart-Service sshd
```

**Then, from your computer** (use the other computer's user name and IP address)

A Mac, with the full path:

```bash
ssh user@192.168.1.27 /usr/local/bin/netfix check
```

A Windows PC:

```bash
ssh user@192.168.1.28 netfix check
```

## If something goes wrong

| What you see | What to do |
|---|---|
| You can't click the download | Sign in to GitHub first. |
| There's nothing under **Artifacts** | Downloads are deleted after 90 days. Pick a newer build. |
| Mac: "command not found: netfix" | Run the installer again, and install on this Mac, not a USB drive. |
| Mac: "Netfix isn't installed at /Applications/Netfix.app" | Move Netfix back to the Applications folder, or install it again. |
| Windows: "netfix is not recognized" | Close the window and open a new one. |
| Windows, over SSH: "netfix is not recognized" | On that PC, run `Restart-Service sshd` in **Terminal (Admin)**. |
| Windows: "Run this as administrator" | Open **Terminal (Admin)** instead of a normal window. |
| Windows: "Windows protected your PC" | Click **More info**, then **Run anyway**. |
| Netfix can't fix the problem | Click **Create a diagnostic report** in Netfix and show the file to someone you trust with computers. |
