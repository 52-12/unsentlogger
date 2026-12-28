# UnsentLogger

Rootless iOS 16.x tweak that logs **retracted ("Unsent") iMessages**, including the original text and attached images/files, by hooking iMessage's own persistence layer. It does **not** use Notification Center, SpringBoard, or APNs.

Built for iPhone14,5 / iOS 16.1 (20B82), but should work on iOS 16.x.

## How it works

The package contains two dylibs:

- **UnsentLogger** — injected only into `imagent` (`com.apple.imagent`), the daemon that loads `IMDaemonCore` and owns `sms.db`. It records unsent messages and images.
- **UnsentLoggerUI** — injected only into `MobileSMS` (the Messages app). It reads the log written by imagent and adds the in-conversation viewer.

Hooks (daemon):

| Process / class | Method | Why |
|---|---|---|
| imagent / `IMDMessageStore` | all `storeMessage:...` overloads | caches each new iMessage's text + attachment GUIDs before anything can retract it; also acts as a fallback detector if a retracted message is stored through `storeMessage` |
| imagent / `IMDMessageStore` | `storeEditedMessage:editedPartIndex:editType:previousMessage:chat:updatedAssociatedMessageItems:` | edit/unsend persistence. `editType == 2` is unsend; `previousMessage` (or the cache) holds the original text, part index, sender, and attachment GUIDs. Logging happens before `%orig` so attachment files can be copied before the daemon removes them. |
| imagent / `IMDAttachmentStore` | `storeAttachment:...` and `updateAttachment:...` | copies each attachment into a rolling cache while it still exists, so unsent images survive even if the daemon deletes the original first |

An iMessage unsend command carries only the target GUID/part index — never the original text. That is why the tweak caches messages on arrival instead of trying to reconstruct them at retract time. Duplicate detections between the hooks are suppressed by GUID + part index.

### In-iMessage viewer

`UnsentLoggerUI` hooks ChatKit in MobileSMS so recovered content opens **inline in the transcript**, directly under the "You unsent a message" / "<Name> unsent a message" line:

| Class | Method | Why |
|---|---|---|
| `CKTranscriptCollectionViewController` | `-_handleTapOnMessageRetractionChatItem:` | tap on a retraction stamp. If the log has an event for that message GUID + part index, toggles the inline expansion (second tap collapses); tapping another retraction line collapses the previous one. Without a logged event it falls through to Apple's normal behavior (e.g. the retry alert on a failed retraction). |
| `CKChatItem` | `-size` | adds the bubble's height to the expanded retraction item only (class-guarded, keyed by message GUID + part index), so the transcript makes room for it. |
| `CKTranscriptStampCell` | `-configureForChatItem:context:` / `-layoutSubviews` / `-prepareForReuse` | hosts the recovered bubble under the stamp text, moves the stamp text into the top band, and cleans up on cell reuse. |

The recovered message is rendered like native iMessage balloons from the sender, with no header, date or close button:

- incoming ("<Name> unsent a message") — gray balloons, left-aligned (`#2B2B2E` in dark mode, `#E9E9EB` in light mode)
- outgoing ("You unsent a message") — blue (`systemBlue`) balloons, right-aligned, white text
- the text and every attachment are **separate balloons** stacked 2 pt apart (like iMessage multipart messages), with an iMessage-style tail on the last balloon
- balloon width hugs the content up to the available width (max 320 pt); text scales with Dynamic Type; links are detected, underlined and open in Safari
- images render as their own rounded balloon (capped at 230 pt tall) and tapping one opens the native iOS Quick Look viewer (`QLPreviewController`) on the saved image file, with system zoom, share and Done controls; unavailable attachments are listed as a note balloon
- expanding auto-scrolls the balloons into view and animates them in; tapping the stamp again animates them out

## Logs on the device

`/var/mobile/Library/SMS/UnsentLogger/`

- `unsent.jsonl` — one JSON object per unsent event (authoritative, for scripts/`jq`)
- `unsent.txt` — human-readable summary of the same events
- `attachments/<message GUID>/NNNN_<filename>` — copies of unsent images/files
- `cache/` — rolling pre-unsend copies of recent iMessage content and attachments (24 h TTL, 512 MB cap, pruned automatically). Cached messages are **not** logged unless they are actually unsent.

Key fields in `unsent.jsonl`:

- `loggedAt`, `guid`, `isFromMe`, `sender`, `service`
- `chatGUID`, `chatIdentifier`, `chatDisplayName`
- `partIndex`, `retractedPartIndexes`, `isFullyRetracted`, `editType`, `detectedVia`
- `text` — full original text before the unsend
- `remainingText` — text left after the unsend (for partial/multipart unsends)
- `attachments[]` — `transferGUID`, `filename`, `type`, `available`, `savedPath`, `relativePath`, `sizeBytes`
- `original` / `after` — full message snapshots before and after

## Install

```sh
scp packages/com.local.unsentlogger_1.1.0_iphoneos-arm64.deb root@<device>:/tmp/
ssh root@<device> 'dpkg -i /tmp/com.local.unsentlogger_1.1.0_iphoneos-arm64.deb'
```

Then reload `imagent` so ElleKit injects the new daemon dylib (respring also works):

```sh
launchctl bootout user/501/com.apple.imagent
launchctl bootstrap user/501 /System/Library/LaunchDaemons/com.apple.imagent.plist
```

Close and reopen the Messages app so MobileSMS loads `UnsentLoggerUI.dylib`.

Uninstall: `dpkg -r com.local.unsentlogger` (the log folder is left in place; delete it manually if desired).

## Build

The device's `imagent` is an **arm64e ABI v2 (ptrauth)** process. Theos on Linux bundles Apple clang 13, which only emits arm64e ABI v1; those slices either are rejected or crash on load on an A15 running iOS 16. Build on macOS with Xcode's toolchain instead.

The included GitHub Actions workflow does exactly that (GitHub-hosted macOS runner, Theos, `ldid`, `dpkg`; currently `macos-15-intel` because `macos-13` is retired and `macos-latest` has long capacity queues):

```sh
gh workflow run build.yml --repo 52-12/unsentlogger
gh run download -R 52-12/unsentlogger -n unsentlogger-deb -D ci-artifact
```

Alternatively on a Mac: `make package FINALPACKAGE=1`.

`build.sh` is a Linux/Theos helper for quick compile checks only; do not install its arm64e output on an A15 device.

## Limits / notes

- Only iMessage service items are logged; SMS/MMS/RCS are ignored.
- If an incoming image was never downloaded to the device before it was unsent, no local file exists to copy; the event is still logged with `available:false`.
- App/balloon messages with no text or file attachments are skipped.
- The rolling cache temporarily stores recent non-unsent iMessages (text metadata + attachment copies) so an unsend can be reconstructed; it is local-only, pruned after 24 h / 512 MB, and is never written to `unsent.*` unless a retraction occurs.
