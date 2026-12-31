import Foundation
import NetfixCLIKit
import NetfixWindows
#if os(Windows)
import ucrt
import WinSDK
#endif

// The Windows `netfix` command (netfix.exe). Installed in C:\Program Files\Netfix, which the installer adds to the
// system PATH (see Windows/scripts/install.ps1).
#if os(Windows)
// Let the console understand the progress line's escape codes (Windows 10 and later).
let stderrHandle = GetStdHandle(DWORD(bitPattern: -12))   // STD_ERROR_HANDLE
var consoleMode: DWORD = 0
if GetConsoleMode(stderrHandle, &consoleMode) {
    _ = SetConsoleMode(stderrHandle, consoleMode | 0x0004)   // ENABLE_VIRTUAL_TERMINAL_PROCESSING
}
#endif
let code = await CLIRunner.main(WindowsPlatform(), args: Array(CommandLine.arguments.dropFirst()))
exit(code)
