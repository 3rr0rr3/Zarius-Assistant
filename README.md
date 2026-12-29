# Zarius for iPhone

Dictate a message, review its transcription, and send it to the same Codex conversation shown in the Windows widget. Tap a reply’s speaker to hear it or enable automatic readback in Settings. With Apple push configured, an alert arrives when a reply finishes on either device. The Windows computer needs to be awake and running Zarius.

## Start the Windows bridge

Quit the existing Zarius widget. From the desktop Assistant folder, generate a private pairing token in PowerShell and launch the widget.

    $env:ZARIUS_PAIRING_TOKEN = python -c "import secrets; print(secrets.token_urlsafe(32))"
    pythonw.exe -B .\codex_widget.pyw --mobile-port 8765

Retrieve the token from your local PowerShell session with `$env:ZARIUS_PAIRING_TOKEN`. To reuse it across restarts, save it in your password manager and set the environment variable to the saved value before launching. The iPhone saves its copy to Keychain. Restarting the widget with a different token invalidates the previous pairing. The token authorizes access to chat and prompt submission in the widget’s current read-only workspace. The regular widget launch leaves the bridge off.

Connect the iPhone to the Windows loopback service through private HTTPS. If both devices are on a private Tailscale network, run `tailscale serve 8765` in a Windows administrator terminal and use the private HTTPS address it prints. Leave that session running and restrict network access to the intended devices. [Tailscale Serve setup](https://tailscale.com/docs/features/tailscale-serve)

## Build and pair

Open Zarius.xcodeproj on a Mac with Xcode. In **Signing & Capabilities**, choose your team and replace `com.example.zarius` with a unique bundle ID. Select an iPhone running iOS 17 or later. In the app, select **Connect desktop** and enter the private HTTPS address and pairing token. Tap the microphone, grant permissions, speak, and tap again to stop. Review the transcription and send it.

For chat without push, remove the Push Notifications capability and clear **Code Signing Entitlements** if your signing team cannot provision push. Dictation prefers on-device speech recognition when available for the iPhone’s current language.

## Enable background reply alerts

1. Enable **Push Notifications** for the app’s bundle ID and sign with the matching capability. The project uses the development push environment for Debug and production for Release.
2. Get an APNs provider certificate and matching private key for that bundle ID. Store both PEM files outside this project on the Windows computer. Install the optional bridge dependency with `python -m pip install "httpx[http2]"`. [Apple’s certificate-based APNs setup](https://developer.apple.com/documentation/usernotifications/establishing-a-certificate-based-connection-to-apns)
3. Before starting Zarius, set `ZARIUS_APNS_CERT` and `ZARIUS_APNS_KEY` to the PEM paths, `ZARIUS_APNS_TOPIC` to your bundle ID, and `ZARIUS_APNS_ENV` to `sandbox` for development or `production` for distribution.
4. Open **Settings → Enable reply notifications** on the iPhone. Send a test prompt, background the app, and check for the alert. The notification says “Your reply is ready.” Open the private chat to read the full reply. The bridge registers one iPhone per running widget. [Apple’s device registration guide](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns)

The app refreshes the conversation approximately every 1.5 seconds while open and connected. Chat and device registration are held in memory for the running Windows widget. Reopen the iPhone app after restarting the widget to re-register for push.
