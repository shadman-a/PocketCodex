# PocketCodex App Store preparation

## Listing draft

**Subtitle:** Your Mac’s Codex workspace

**Description:** Browse projects, find past conversations, and follow Codex replies from your iPhone or iPad. PocketCodex connects directly to a Mac you configure using SSH and supports saved chats, queued follow-ups, and on-device reply alerts. No subscription or purchase is handled by PocketCodex. Compatible with the Codex CLI; PocketCodex is independently developed and is not affiliated with OpenAI.

**Requirements to disclose:** A Mac you own or are authorized to use, Remote Login, a signed-in Codex CLI, and network access to that Mac. Python 3 and a Codex CLI supporting Unix sockets are required for persistent sessions. The app does not support file editing, guarantee background monitoring, or include a Codex account.

**Screenshots to capture from the Release build:** Chats and project history, a streamed response, and the wide workspace. Use a synthetic repository and conversation; do not include personal or workplace data. Capture the iPhone and iPad sizes appropriate to the supported device families. Check Apple’s current screenshot requirements for the SDK used.

## Before requesting review

- Run `bash Scripts/check-ios-release.sh` on macOS with a current Xcode. Then test a physical phone against a controlled Mac, including host-key rejection, successful pairing, reconnect during an active turn, and all three tabs in the expanded layout. The script builds only for Simulator and does not sign, archive, upload or submit.
- Publish the PocketCodex policy (the source is `PocketCodex/PocketCodex/PrivacyPolicy.txt`) at a public HTTPS URL and enter it in App Store Connect. Connection → Privacy Policy shows the bundled copy. Verify App Privacy answers against the shipped dependencies and the complete Mac-to-Codex data flow rather than reusing another app’s answers.
- Review SSH and bundled crypto dependencies for Apple’s export questionnaire. Do not assume exemption or set export-compliance flags until the actual classification is confirmed.
- Confirm the store name and any use of the Codex mark against OpenAI’s brand guidance; keep the independent-app disclosure.
- Prepare an Apple reviewer path that does not require private credentials, a work Mac, or the developer’s personal SSH keys. The existing preview is DEBUG-only and is **not** an App Review demo. Before submitting, provide a supported review setup with non-personal sample data or a Release-accessible demo that exercises the real flows. Determine whether Apple considers this app-specific SSH interface subject to its remote desktop guideline, particularly the LAN requirement in 4.2.7. Do not assume that VPN access or an external review Mac is acceptable under that rule.
- Select the Apple Developer team and confirm the bundle ID `cc.shadman.pocketcodex`, build number, support URL, age rating and review notes in App Store Connect. Create and validate a signed archive. Do not upload or submit until the owner approves the intended build and destination.

References: [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) · [SDK requirements](https://developer.apple.com/support/upcoming-requirements/) · [Privacy manifests](https://developer.apple.com/documentation/technotes/tn3183-adding-required-reason-api-entries-to-your-privacy-manifest) · [Export compliance](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance) · [OpenAI brand guidelines](https://openai.com/brand/)
