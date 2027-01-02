# Mosh Terminal App Store listing

English (US) copy for version 1.2.

Counts leave out the final line break.

- `name.txt`: 13 of 30 characters
- `subtitle.txt`: 28 of 30 characters
- `promotional_text.txt`: 134 of 170 characters
- `description.txt`: 1869 of 4000 characters
- `keywords.txt`: 98 of 100 bytes
- `release_notes.txt`: 388 of 4000 characters

## Where each claim comes from

| Claim | Proof |
| --- | --- |
| iPhone and iPad, iOS or iPadOS 17 or later | `MoshTerminal.xcodeproj/project.pbxproj` |
| Sessions follow you between networks | `MoshTerminal/Services/RoamingDatagramSocket.swift` |
| Reconnects when you return to the app | `MoshTerminal/Services/ConnectionManager.swift`, `MoshTerminalTests/ConnectionManagerTests.swift` |
| A tmux session per host, on for new hosts, can be turned off | `MoshTerminal/Model/HostProfile.swift`, `MoshTerminal/HostEditorView.swift`, `MoshTerminal/Services/MoshBootstrapper.swift` |
| Shows the tmux install command and asks first | `MoshTerminal/TerminalView.swift`, `MoshTerminal/Services/MoshBootstrapper.swift` |
| Predictions, with an off switch | `docs/prediction.md`, `MoshTerminal/SettingsView.swift` |
| Key bar keys, Ctrl shortcuts, paste, F1 to F10 | `MoshTerminal/TerminalView.swift` |
| Swipe to scroll in tmux, pinch to resize text | `MoshTerminal/TerminalSessionController.swift` |
| Host status and last connected time | `MoshTerminal/HostsListView.swift` |
| Several hosts connected at once | `MoshTerminalTests/ConnectionManagerTests.swift` |
| RSA and Ed25519 import, Ed25519 generation | `MoshTerminal/Security/SSHPrivateKeyValidator.swift`, `MoshTerminal/KeyManagementView.swift` |
| Keys in the Keychain, this device only | `MoshTerminal/Security/KeychainPrivateKeyStore.swift` |
| Fingerprint approval, changed fingerprints blocked | `MoshTerminal/Services/SSHHostKeyVerifier.swift` |
| No analytics or tracking | `docs/PRIVACY_AND_EXPORT_COMPLIANCE.md`, `MoshTerminal/PrivacyInfo.xcprivacy` |
| Terminal themes, keep awake | `MoshTerminal/AppTheme.swift`, `MoshTerminal/AppSettings.swift` |
| mosh-server, UTF-8 locale and UDP needed | `MoshTerminal/Services/ConnectionFailure.swift`, `SPEC_V1.md` |
| What's New: resizes on fold, unfold and rotation | `MoshTerminalTests/TerminalGridSizerTests.swift`, `MoshTerminal/StableTerminalView.swift` |
| What's New: key bar beside the fold on iOS 27.1, side insets | `MoshTerminal/TerminalView.swift` |
| What's New: host list beside the terminal | `MoshTerminal/HostsListView.swift` |
