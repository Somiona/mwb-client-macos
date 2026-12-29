# MWB Client for macOS

Share a mouse, keyboard and clipboard with up to three other computers on your local network. This independent Swift app interoperates with [Mouse Without Borders in Microsoft PowerToys](https://learn.microsoft.com/en-us/windows/powertoys/mouse-without-borders). It is unaffiliated with Microsoft.

The default protocol matches [PowerToys v0.103.3551](https://github.com/microsoft/PowerToys/tree/v0.103.3551/src/modules/MouseWithoutBorders/App) and uses authenticated encryption on both connections.

For **PowerToys 0.101 or 0.102** only, disconnect, turn on **Advanced → Network → Use legacy protocol**, then host or join again. This setting applies to the entire group. Every peer must use the same protocol. Legacy mode lacks authenticated encryption. Leave it off when using current PowerToys. The app never falls back automatically.

## Pair computers

Give each computer a unique name of 1–32 printable ASCII characters without spaces or commas. Use a trusted network and allow local network access. Mouse Without Borders uses TCP 15101 for control messages and TCP 15100 for clipboard transfers.

- **Start a group on this Mac.** In **Connection → Host on this Mac**, select **Start listening**. Use the eye button to reveal this Mac’s read-only **Pairing key**. On Windows, enable Mouse Without Borders and enter this Mac’s name and key. If you select **New key**, reconnect the other computers with it.
- **Join an existing group.** In **Connection → Connect to another computer**, fill in **Hostname or IP** and **Security key** using the other computer’s details. Select **Connect**. A successfully identified computer appears automatically in **Screen Layout**.
- **Switch groups.** Select **Disconnect**, then start listening or connect to another computer. Each session uses the active group’s key in both directions. The Mac keeps its host key and the target’s security key in separate Keychain entries. Auto-connect and wake resume the last selected mode.
- **If a name does not resolve**, configure the name and IP mapping on the computer making the connection. On the Mac, disconnect and open **Advanced → Network**. Enter one pair per line, for example `OFFICE 192.168.1.10`. Check the per-computer status under **Connection**.
- **Grant Accessibility** in macOS **System Settings → Privacy & Security** to share keyboard and mouse input. The app starts input sharing only after pairing with an online computer. Clipboard sharing can run independently.

## Use the group

In **Screen Layout**, drag computers to swap slots, choose a single row or two rows and set whether the pointer wraps at the outer edge. Empty and offline slots are skipped. Control-click a tile to control that computer, request a screenshot or remove a peer. Use **Refresh** to reconnect the group.

Move through an outside edge to switch computers. You can stop on the last pixel to click or slide along the edge. With **Wrap mouse** enabled, continuing past the far edge can bring you back to the first computer. While you control another computer, the Mac parks its cursor just inside the display you left. Changing the Mac display configuration returns control to the Mac.

Both mouse modes use unaccelerated device movement while the pointer is parked. Some virtual pointing devices supply only a cursor position. If you switch to one of these devices while controlling another computer, press **Control + Option + Escape** to return to the Mac.

With **Hide cursor when controlling another computer** enabled, MWB briefly waits for a quick reversal, then gives a transparent panel focus so macOS can hide and disconnect the pointer. The previous Mac app may dismiss menus or end text composition when it loses focus. MWB returns focus when you come back, unless you selected another app. Turn this option off to keep the Mac app in front.

| Default shortcut | Action |
| --- | --- |
| Control + Option + Escape | Return control to this Mac |
| Control + Option + F1 through F4 | Switch by layout slot |
| Command + Control + Option + E | Toggle Easy Mouse |
| Command + Control + Option + R | Refresh connections |
| Command + Control + Option + M | Toggle control of all computers |
| Command + Control + Option + L twice within half a second | Lock the group |

**Advanced** also offers number keys 1–4 in place of F1–F4, custom shortcut letters, relative mouse motion, corner blocking, full-screen exceptions and an optional on-screen cursor.

**Advanced → Keyboard** follows the active Mac input source by default. If Windows uses a different layout, choose **US (ANSI)** or **Brazilian (ABNT2)**. This controls the slash, backslash, brackets and keypad decimal in both directions.

Enable **Swap Option and Command** to pair Command with Alt and Option with the Windows key in both directions. Local shortcuts stay the same. **Advanced → Mouse → Invert scrolling from Windows** reverses incoming vertical and horizontal scrolling.

If clicks stop working, open **Advanced → Diagnostics → Mouse button counts**. Compare the totals before and after one click on the remote computer. **Submitted** counts outgoing button messages per destination. **Written** counts completed network writes on this Mac. Windows does not acknowledge individual clicks. The counters keep only left and right press and release totals in memory. They survive **Refresh** and clear on **Disconnect** or quit.

## Clipboard and files

- Enable **Share clipboard** on both sides. New text, RTF, HTML and images can be shared. Small content travels on the message connection. For larger content and files, switch to the receiving computer within 30 seconds of copying.
- **Copy and paste** one local file up to 100 MiB. Switch to the receiving computer to start the transfer. On macOS, the file is ready to paste once the transfer finishes.
- **Drag** one local file across the screen boundary and release on the destination. When leaving the Mac, cross at least 100 points away from a corner. A drop on the Mac leaves the clipboard and the frontmost app alone. Folders, network files and batches of files are unsupported.
- **Incoming files** are saved in `~/Desktop/MWB`. Allow Desktop folder access when prompted. If a name already exists, the new file gets a numbered suffix.
- **File transfers** shows progress and recent files. Open it from the sidebar or the menu bar. Drag a received file into any app that accepts file drops, double-click to open it, or choose **Copy** from its context menu. Clearing the tray leaves the files on disk. The tray keeps up to 30 finished transfers until you quit.
- **Screenshots** require explicit opt-in on the Mac being captured and Screen Recording permission. This Mac shares its main display. Incoming screenshots go to the clipboard.

Windows services, UAC and login desktops are outside the macOS app's scope. The automated tests cover the network transfer. Physical input and Finder-to-Explorer drag gestures still need hands-on verification.

## Build and test

Use Xcode 26 or later with Swift 6 and a current [XcodeGen](https://github.com/yonaskolb/XcodeGen). Select a full Xcode installation as your active developer directory. Xcode builds the Icon Composer asset for macOS 14 and later. The app has no third-party runtime dependencies.

```sh
brew install xcodegen
make generate
make build CONFIG=Release
make test
```

The Release build produces one [universal Mac app](https://developer.apple.com/documentation/apple-silicon/building-a-universal-macos-binary) at `build/Products/Release/MWBClient.app`. Xcode builds both Apple silicon (`arm64`) and Intel (`x86_64`) code into the same executable. The build checks both architectures and verifies the app signature before packaging.

Use `make run` for a local Debug build. Change targets and build settings in `project.yml` and regenerate the Xcode project after adding, renaming or removing files.

To compile the executable with Swift Package Manager, run `swift build -c release`. The standalone Command Line Tools can build it with the macOS 26 SDK. If the default SDK requires a missing `SwiftUIMacros` plugin, select an installed 26.x SDK, for example `swift build -c release --sdk "$(xcrun --sdk macosx26.5 --show-sdk-path)"`. Use full Xcode for XCTest and the installable app bundle with its icon, permissions and version information.

The optional interoperability suite requires the .NET 11 SDK. It compiles Microsoft's packet and encryption code into loopback peers for PowerToys v0.103.3551, v0.102.3290 and v0.101.2362.0. The script fetches missing references into a temporary directory.

```sh
make interop
# Or supply local checkouts of the three tags
make interop POWERTOYS_ROOT=/path/to/v0.103.3551 \
  POWERTOYS_102_ROOT=/path/to/v0.102.3290 POWERTOYS_101_ROOT=/path/to/v0.101.2362.0
```

The [protocol guide](docs/protocol/00.%20overview.md) links to the reference sources. Tests use disposable keys, temporary files and a private pasteboard. They do not require LAN credentials.

Run `make benchmark` with the same reference checkouts for a local input performance check. It sends synthetic movement and alternating button presses through the Mac router to each PowerToys reference peer. The benchmark verifies button order, total movement and inline image framing. It reports round-trip times through the echo peer, including the wait for a later position when moves merge. The clipboard time covers receipt of the first fragment through the end marker.

Three 1,000 Hz runs compare ordinary absolute movement (`pointer`) with a confirmed file drag under a simulated system cursor lock (`file`) or software parking (`backgroundFile`). The `echo-gap` metric measures the interval between consecutive movement replies received on the Mac. Tests use a temporary file and stub out cursor operations. They exclude physical input, Finder, LAN latency and desktop rendering.

## License

See [LICENSE](LICENSE). The macOS [app icon](MWBClient/Resources/MWBIcon.icon) is adapted from the [Windows application icon](https://github.com/microsoft/PowerToys/blob/v0.103.3551/src/modules/MouseWithoutBorders/App/Logo.ico). See [third-party notices](MWBClient/Resources/ThirdPartyNotices.txt).
