# GPUI on iOS

Build and launch the [tap counter](main.zig) on an Apple silicon Mac. The example follows [GPUI's iOS example at 8033604e6b36](https://github.com/zed-industries/gpui/blob/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_platform_ios/examples/ios.rs). It opens a single UIKit window, draws the title and button with Core Text and Metal, and increments the counter on each tap.

## Run the integration check

Use Zig 0.17.1, Python 3.9 or later and a full Xcode installation with an iOS Simulator SDK, an installed iPhone runtime and Metal support. The arm64 simulator deployment target is iOS 15.0. The commands below run from the repository root.

```sh
zig version
xcrun --sdk iphonesimulator --show-sdk-path
xcrun simctl list runtimes
bash examples/ios/build-simulator.sh
python3 examples/ios/verify.py
```

The build uses `zig build ios-example` to generate a static archive and Xcode's SDK and Clang to link the [small Objective-C host](host.m). It signs `zig-out/ios/ZGPUIIosExample.app` ad hoc for the simulator. It needs no developer account or provisioning profile.

The build creates the app bundle and a macOS screenshot checker in `zig-out/ios`. Build both on the Mac that will perform verification. The [standalone workflow](../../.github/workflows/ios.yml) runs the same commands on `macos-15` with the repository's checksum-pinned Zig installation. [verify.py](verify.py) chooses an available runtime, creates a new iPhone simulator and deletes only that simulator on exit. A successful run prints `Simulator check passed` for both launches, reports the pixel counts and leaves `zig-out/ios/simulator.png` for inspection.

- The first launch waits for UIKit foreground and active notifications. It checks the key window, status bar, screen scale, Metal drawable, scroll and edge recognizers, and empty text responder. It delivers keyboard rectangles and a malformed value to the GPUI observer. It sends a browsing activity and a memory warning directly to the delegates. No web page opens and no system memory pressure is generated.
- UIKit has no public initializer for a synthetic touch. The check sends a contact sample to the rendering view's touch selectors at the center of the actual GPUI button. It requires exactly one click and a redraw, then checks the simulator screenshot for background, button and text colors. This exercises the input adapter and display. Test physical touch hardware separately.
- The second launch uses [the editor example](../input.zig). [The protocol check](editor.m) calls the real `UITextInput` and `UIKeyInput` methods on the main thread between frame callbacks. It checks UTF-16 offsets, selection, combining marks, emoji deletion, marked text and candidate geometry. It verifies that native resignation survives a repaint, that GPUI can refocus the field and that positions from the previous session cannot edit it.

The runner starts the 75-second application deadline as soon as the app writes its first status or the launch command returns, whichever comes first. A cold simulator has up to five minutes for the first launch command and two minutes for the second. Both the command and the app must succeed. A timeout reports the last observed status. Run `python3 -B examples/ios/test_verify.py` to test the deadlines without a simulator.

If Xcode reports a missing SDK, point `DEVELOPER_DIR` at the full Xcode developer directory for this shell. If no device is available, install an iOS runtime in Xcode. On failure the verifier prints the last application stage or error and requests recent logs for the example process. A missing Metal device or a blank frame fails the check.

## Tap the button yourself

Choose a booted simulator's identifier and use that exact device for both commands. The first command installs or replaces this example bundle on that device.

```sh
xcrun simctl list devices booted
UDID='replace-with-your-simulator-identifier'
xcrun simctl install "$UDID" zig-out/ios/ZGPUIIosExample.app
xcrun simctl launch "$UDID" org.zgpui.ios-example
```

Expect a dark full-screen view titled **GPUI on iOS** with a blue **Taps: 0** button. Tap twice to see **Taps: 2**. Rotate the simulator to verify centering and background the app, then return to verify that the counter survives. Remove the sample with `xcrun simctl uninstall "$UDID" org.zgpui.ios-example`.

## Embed the backend

The [Zig entry point](main.zig) creates `gpui.gpui_platform.application` on the main thread and calls `Application.run`. The iOS backend owns `UIApplicationMain`. Keep the allocator and I/O implementation alive through all pending tasks and GPU completions. The iOS factory always selects UIKit, including through the headless entry point.

Use [app/Info.plist](app/Info.plist) as the single-scene manifest. Keep `GPUIIosSceneDelegate` in the application role's default configuration so UIKit can restore a session without asking the application delegate again. Keep `CADisableMinimumFrameDurationOnPhone` for full-rate display links. The [build script](build-simulator.sh) lists the required frameworks, including Safari Services for in-app web links. Register app URL schemes in your own property list.

If Metal cannot acquire a drawable, the Zig window returns `.deferred` so the frame can be submitted again. This follows the [GPUI draw outcome contract](https://github.com/zed-industries/gpui/blob/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui/src/platform.rs#L1343-L1353). The pinned iOS implementation returns `Presented` after calling its renderer even when the renderer returns early.

The [platform implementation](../../src/ios.zig) follows the experimental [pinned iOS backend](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_platform_ios). UIKit owns window placement, chrome, fullscreen state and process termination. Only one window scene is supported. File pickers, save dialogs and idle-sleep prevention return unsupported errors. Clipboard support is plain text. The simulator checks leave the keychain and pasteboard alone. They do not validate physical-device signing, ProMotion timing, external displays, real associated-domain routing or hardware gestures.
