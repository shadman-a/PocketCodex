# Pocket Codex v0.1

A **native SwiftUI iPhone app** that runs Codex on your own Mac via **SSH**, with project-specific chat history and streamed responses. A bundled Python bridge keeps the native Codex process independent of the phone’s SSH transport. No browser view or external relay is necessary.

**Status:** The earlier version was installed and paired with a physical iPhone. This update builds successfully for the iOS Simulator and passes local regression checks; it has not been deployed. The new persistent bridge still needs integration verification with the work Mac.

## V1 features

- Indigo terminal app icon with light, dark, and tinted appearances.
- Adaptive native Chats, Projects, and Pinned sidebar with a conversation detail pane on wide Duo layouts, and native stack navigation when compact. Selection survives layout changes. Projects and pins mirror the connected Mac’s desktop sidebar; you can also add a folder manually.
- Recent chats load automatically on connection, 30 at a time. Scroll to load more; search queries the Mac’s saved history. Archived chats are available from Chat options. Opening a chat loads its latest 20 turns; tap **Load earlier messages** for older turns. Project and pinned views load when opened.
- Conversation UI with formatted Markdown, headings/lists/tables, horizontally scrolling code blocks, copy/select/share actions, and a growing multiline composer.
- Drafts are restored per chat with SceneStorage and clear only after the Mac accepts a message. Streamed replies follow the bottom until you scroll away; a Latest button returns you to the response.
- Stop interrupts the active Codex turn; failure and disconnected states appear inline.
- Queue up to ten follow-ups, edit/remove them before sending, or steer the current turn explicitly. Queues pause after Stop, disconnect, backgrounding, or relaunch and require Resume. An uncertain send is checked against the Mac’s turn before another message is allowed; prompts are never automatically replayed.
- Choose a model and supported reasoning effort from your Mac’s live model catalog. Inspect tool activity and context usage, find loaded messages, and toggle code wrapping. Hardware keyboard shortcuts: Command-N new chat, Command-Return send/queue, Command-period Stop, Command-F find.
- Private offline library cache restores recent chats, pinned items, projects, bounded transcripts, and queued drafts. Each cache is scoped to the Mac login and verified host key and excluded from device backups.
- SSH connection with Ed25519 **key authentication** and pinned Mac **host key**.
- Codex's built-in session persistence. The app stores projects + connection settings on the device; private login key in Keychain.
- Read-only sandbox and denial of escalated permissions. **This v1 is for chats and codebase questions, not editing files.**

## Notifications and Live Activity

Enable **Reply notifications** and **Live Activity** in Connection. The first reply requests iOS notification permission. Completion/failure alerts reopen their chat when tapped and are suppressed while you are already viewing that chat. Alert text contains no prompts or response snippets.

On iOS 26+, a user-started reply requests a native continued-processing Live Activity with current status and a system cancel control. It shows actual turn activity without predicting remaining time. Cancelling or expiring system monitoring ends phone updates; it does not interrupt the Mac turn. Use **Stop** inside the chat to interrupt Codex. iOS controls background runtime and can expire the session; older iOS versions use a short background execution allowance. Force-quitting stops live updates. This is not an APNs push relay, and it cannot notify you of arbitrary Mac-side chats while the iPhone app is terminated.

## Mac prerequisites

- A Mac running a signed-in, up-to-date `codex` CLI supporting `app-server --listen unix://PATH`, plus Python 3. The app reports an error if either prerequisite is missing.
- macOS Settings → General → Sharing → Remote Login enabled for your user.
- Reachability to that Mac from your phone (local Wi-Fi or an authorized VPN / Tailscale connection).
- SSH server configured to accept public-key authentication.

On your Mac, check:

```bash
whoami
/bin/zsh -lic 'command -v codex && codex --version && command -v python3'
cat /etc/ssh/ssh_host_ed25519_key.pub
```

The last command prints the **Mac's public host key**, not your login key. Paste the *entire* `ssh-ed25519 AAAA...` line into the app's **Mac host public key** field. Obtain it directly from your trusted Mac; don't trust an unverified key from the network.

## Install and pair

1. Open `PocketCodex.xcodeproj` in Xcode 16 or later. Let Swift Package Manager resolve dependencies.
2. Set your Apple development team in **Signing & Capabilities**, select your iPhone, and Run.
3. Open **Connection** in the app. It generates an Ed25519 **login key pair on your iPhone**. Tap **Copy public key**.
4. On your Mac, run:

   ```bash
   mkdir -p ~/.ssh && chmod 700 ~/.ssh
   nano ~/.ssh/authorized_keys
   chmod 600 ~/.ssh/authorized_keys
   ```

   Paste the copied `ssh-ed25519 ... pocket-codex-iphone` line as a **new line** in `authorized_keys`, then save. Keep other keys intact.
5. Enter the Mac hostname/IP, your macOS username (`whoami`), port 22 (unless customized), and the verified Mac host public key. Tap **Connect to Codex**.
6. Open **Projects** to see your Mac’s saved Codex projects, or tap **+** to add an absolute path such as `/Users/yourname/Projects/my-app` (must exist on the **Mac**).
7. Open the project, tap the compose button to create a Codex chat.

**Note:** If your Mac is reachable only on a local network, you must be on that network. SSH already working on your Mac doesn't automatically make it reachable from cellular. Use only employer-approved remote-access tooling on a work machine.

## Architecture

```text
SwiftUI iPhone app
  ├─ settings (UserDefaults), login key (Keychain)
  ├─ bounded, host-key-scoped library cache (Application Support)
  └─ Citadel SSH connection (host key pinned)
          │ JSON-RPC on an SSH exec channel
          ▼
Mac: bundled Python stdio/WebSocket bridge
          │ private Unix socket, no TCP listener
          ▼
Detached native codex app-server
          │ saved threads, running turns, streaming notifications
          ▼
Codex using the Mac’s authorized CLI credentials
```

**Keep Mac session running** is enabled by default, including for existing saved connections. The bridge starts or reuses a native App Server at `$CODEX_HOME/pocket-codex/session.sock` (default `~/.codex/pocket-codex/session.sock`). The private directory is mode 0700 and socket 0600; startup is serialized. Codex versions that publish a hashed socket alias are supported after checking alias ownership, the expected hash, and its private target directory. Bridge exit or SSH loss leaves this process running. Server diagnostics are stored beside the socket in `server.log`. Restarting the Mac or terminating that process still ends its running work.

SSH health checks run every 25 seconds. Automatic reconnect uses bounded exponential backoff, reacts to network restoration, and checks health when returning to the foreground. Pending turns are saved before a send, then resumed and reconciled from Mac history after reconnect. A missing acknowledgement never triggers an automatic resend. If the Mac cannot confirm the previous turn, the chat asks you to sync or explicitly review it before sending again.

**iOS cannot keep an SSH socket alive indefinitely after the app closes.** Continued processing extends eligible background work at the system’s discretion. Force-quitting stops phone updates and local completion notifications; the detached Mac process can continue, and reopening reconnects and recovers its state. This does not add APNs push delivery or an always-running iOS service. Disabling **Keep Mac session running** uses the original direct stdio App Server transport, without the detached-process guarantee.

The bridge exposes no network App Server port. The work account must permit Codex CLI use; SSH cannot override company workspace restrictions. All new and resumed turns retain the read-only sandbox and deny escalation requests.

## Not included in V1

- File editing, shell approvals, diffs, screen/video stream.
- Guaranteed notification delivery after iOS expires the background session or the app is force-quit.
- Password authentication or importing an existing SSH login key. The app generates its own dedicated identity instead.
- Automatic folder browsing on the Mac. Add absolute paths manually.
- Chat history stored on other Macs or cloud services and not available through the connected Mac’s Codex App Server.

## Chat design references

The Duo layout and chat controls take cues from the [Codex mobile workflow](https://learn.chatgpt.com/docs/mobile.md) and [remote engineering guidance](https://developers.openai.com/blog/mastering-codex-remote-for-engineering.md): project context, task status, queued follow-ups, and explicit steering. The conversation follows [Apple’s text-view guidance](https://developer.apple.com/design/human-interface-guidelines/text-views) for selectable text and system typography, and the [ChatGPT mobile message-action pattern](https://help.openai.com/en/articles/8142208-chatgpt-ios-and-android-app-faq) for copy, selection, and sharing. Assistant messages use an open transcript, while user messages use a restrained bubble. Reading older content suspends automatic following; earlier-message pagination preserves the reading anchor.

## Validation

Run the paging checks without SSH or iPhone dependencies from the repository root:

```sh
swiftc -parse-as-library -o /tmp/pocket-history-check PocketCodex/PocketCodex/Models.swift PocketCodex/PocketCodex/LocalCache.swift PocketCodex/PocketCodex/PocketStore.swift Tests/HistoryPagingChecks.swift
/tmp/pocket-history-check
python3 -m unittest discover -s Tests -p test_mac_bridge.py -v
```

The checks cover lazy loading, deduplication, cursor exhaustion, search races, archived/search filters, project roots, pinned ordering, message pagination, failed/accepted sends, queued interruption, streaming Markdown parsing, notification routing/suppression, the Live Activity lifecycle, recovery without prompt replay, queue/steer behavior, model forwarding, tool/context events, host-key cache isolation, and bounded cache retention. Python checks cover WebSocket framing and validation, safe socket paths, and detached server reuse across two transports using a fake Codex executable. These are local checks, not a work-Mac integration test.

## Technical notes

- App server protocol: https://learn.chatgpt.com/docs/app-server
- SSH library: https://github.com/orlandos-nl/Citadel (plus its SwiftNIO dependencies)
- Host validation: the full verified Ed25519 public host key is pinned via `SSHHostKeyValidator.trustedKeys`, **never** `acceptAnything`.
- Sidebar compatibility: the app reads only project names/roots and pinned thread IDs from the Mac’s `$CODEX_HOME/.codex-global-state.json` (default `~/.codex`). This desktop file format can change; failures show a retry state, while chat browsing still works.
- Coding mode: read-only. Escalated approval requests are denied.
- The app loads login and interactive shell configuration to resolve Codex installations configured in `.zprofile` or `.zshrc`. Connection diagnostics are saved to `Documents/connection.log` in the app container.
- Recovery and foreground reconnect are automatic when enabled. Background execution remains subject to [iOS runtime limits](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados).

## Next versions

V2: write mode with an approvals UI and diff review. V3: optional Mac screen preview using ScreenCaptureKit and a secure media channel.
