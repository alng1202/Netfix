# Netfix

A local tool for home users that finds out why their internet or computer isn't working properly, and fixes it.
macOS 14+ (SwiftUI) and Windows 10/11 (C# WPF).

## Rules

- **Home users only.** Everyday words, one short action per step, buttons named exactly. No workplace features: no
  device management, no support-team integrations, no remote computers. "Get help" steps use `Support`.
- **Local only.** Touch only this computer and its local network. Never contact an internet server. No AI models.
- **OSI layers 1–4 only** (`OSILayer`), checked bottom-up; `NetworkAdvisor` hides problems a lower layer explains.
- **Every problem has a fix:** one click where it's safe, otherwise a few simple steps.
- **Nothing changes without a click.** The exception is the opt-in **Fix problems automatically**
  (`Fix.runsAutomatically`): never a fix that needs a password or a confirmation.
- **Vendor-neutral fixes.** Use the system's own mechanisms, not one product's internals.
- The `netfix` command is look-only. Its contract is `CLI/docs/CLI-Convention.md`.
- **Test data is made up.** Never paste real names, addresses, serial numbers or network names into tests or docs.

## Code notes

- Mac code is in `macOS/Sources/Netfix`: `Model`, `Diagnostics`, `App`, `Views`, `CLI`. The app's binary is also the CLI.
- **Don't use SwiftUI `@State`:** the Command Line Tools SDK can't compile it. Keep view state in `AppState`.
- **Don't use `MenuBarExtra`:** it kept the CPU at 100%. `StatusBarController` uses `NSStatusItem`.
- Keep idle CPU near 0%: no animation loops forever on an idle screen. Respect Reduce Motion.
- Anything new that Netfix saves outside UserDefaults goes in `Uninstaller.leftovers`.
- Run `./macOS/scripts/test.sh` after changes.
- Screenshots: `NETFIX_SNAPSHOT=/tmp/netfix .build/debug/Netfix`.
