# Kraken for iPhone

**Developer alpha · v0.1.0-alpha.2 · Use at your own risk.** Use one test account, disposable data and a private network. Kraken can run commands and change files. Keep production systems and credentials out of this test.

[Owner and setup](https://github.com/Obscuretone/kraken-server/tree/v0.1.0-alpha.2) · [Mac app](https://github.com/Obscuretone/kraken-mac/tree/v0.1.0-alpha.2) · [Gateway and web](https://github.com/Obscuretone/kraken-relay/tree/v0.1.0-alpha.2) · [iPhone app](https://github.com/Obscuretone/kraken-iphone/tree/v0.1.0-alpha.2)

The SwiftUI app connects through a private HTTPS site. It does not connect directly to the owner’s invitation endpoint. You need a signed build for your phone, a trusted gateway and an OIDC issuer configured as described in [Gateway setup](https://github.com/Obscuretone/kraken-server/blob/v0.1.0-alpha.2/linking/guides/GATEWAY.md). The app calls this login route **ntka**. There is no built-in service address.

## Chat and approvals

While a reply is in progress, tap **Steer** to change course or **Queue** to send a follow-up after it finishes. When a tool asks for permission, you can review the arguments before you decide.

<p align="center">
  <img src="docs/screenshots/iphone-chat.png" width="33%" alt="A release notes review in progress with a follow-up ready to steer the current turn or queue for later.">
  <img src="docs/screenshots/iphone-approval.png" width="53%" alt="A calendar tool asks to create an event. You can allow it once, allow it for the session or decline.">
</p>

*SwiftUI previews of the iPhone app with sample data.*

## Build

Use an iPhone running iOS 17 or later and Xcode with the iPhoneOS SDK. Both package resolutions pin SwiftProtobuf 1.43.0. The checked-in `protocol.lock.json` ties the app to the server’s command set, owner protocol and frame schema.

For an unsigned compile from this repository, use the following. It produces no installable phone app.

~~~sh
xcodebuild -project ios/Kraken.xcodeproj -scheme Kraken -configuration Release \
  -destination 'generic/platform=iOS' -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO build
~~~

For your own phone, verify the unmodified four-source checkout first. Make a separate working copy for signing. Open `ios/Kraken.xcodeproj`, choose the **Kraken** target, set your team and a bundle ID you control under **Signing & Capabilities**, and choose your test device. Build and run from Xcode. Keep signing files and profile changes out of the release. Do not install another app using the same `kraken-ios` callback scheme on the test phone.

## Pair this iPhone

1. On a trusted computer, [join the gateway to the owner](https://github.com/Obscuretone/kraken-server/blob/v0.1.0-alpha.2/linking/guides/START-HERE.md#5-pair-a-gateway-or-a-terminal-client) and [configure the private HTTPS site](https://github.com/Obscuretone/kraken-server/blob/v0.1.0-alpha.2/linking/guides/GATEWAY.md).
2. Enter the exact **Gateway address** on the phone. Choose **Sign in with ntka**, complete the issuer challenge and confirm **Connect this iPhone** for the request you started.
3. When **Approve this iPhone** appears, compare the entire 32-character ID with the value you type on the gateway. Run these commands in the local kit directory there.

~~~sh
G="$HOME/.kraken-lab-gateway"
read -r ID
./kraken-link approve "$G" "$ID" "Everyday iPhone"
./kraken-link devices "$G"
unset ID
~~~

Choose **Check again**. Verify the expected workspace. Enable **Turn On App Lock** in **Account**. If the phone goes missing, [disown the ID on every gateway](https://github.com/Obscuretone/kraken-server/blob/v0.1.0-alpha.2/linking/guides/RECOVERY.md). Signing out alone leaves the device approved.

## Idle and wake check

The foreground app renews its connection every five seconds without a chat action. A backgrounded phone disconnects and checks access again when you return. An expired account can require sign-in. The default edge ticket lasts four minutes. See [longer sessions](https://github.com/Obscuretone/kraken-server/blob/v0.1.0-alpha.2/linking/guides/GATEWAY.md#idle-time-sleep-and-account-expiry) for a compatible issuer.

Test just the timer policy without a phone or gateway.

~~~sh
test_dir=$(mktemp -d)
xcrun swiftc -parse-as-library ios/Kraken/WorkspaceLease.swift \
  ios/Tests/LeaseSchedule.swift -o "$test_dir/lease-schedule"
"$test_dir/lease-schedule"
~~~

On a physical test phone open a disposable chat and leave an unsent draft. Wait a minute, lock it for a minute and unlock. Check the same chat returns without an extra turn. Repeat after disowning the device while asleep. The old ID must be denied. A draft can disappear after sign-out, revocation or process termination.

## Rights and reporting

Read [NOTICE.md](NOTICE.md) and [SECURITY.md](SECURITY.md) before use. Do not post chat content, credentials, private folders, pairing codes or screen recordings of sign-in in public issues.
