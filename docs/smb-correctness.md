# XMP correctness on SMB

Run this opt-in integration suite on a Mac when changing sidecar I/O, conflict resolution, hydration or journal recovery. The default `Pickture-NoUI` plan needs no SMB server.

## Run in Xcode

1. Follow the [disposable Samba setup](../.agents/skills/smb-performance/server/setup.md) once. Use a local Podman machine with the repository's `pickture-smb` container on `127.0.0.1:1445`. On subsequent runs, use `podman machine start` and `podman start pickture-smb` if stopped.
2. Open `Pickture/Pickture.xcodeproj`, select the **Pickture** scheme and **My Mac**, then choose **Product → Test Plan → Pickture-SMB**.
3. Run **Product → Test** (⌘U). Allow several minutes. Keep the SMB benchmark and other clients off this test share during the run.
4. Switch back to **Pickture-NoUI** for regular development. If you started the server just for this run, use `podman stop pickture-smb`. Stop the Podman machine only if nothing else is using it.

The hostless macOS test target compiles the app's Swift sources directly. It starts [a helper](../tools/smb/correctness.py) using the checkout path, system Python 3, `expect`, `mount_smbfs` and Podman. Run from a local checkout with the repository's hidden `.agents` directory present. Missing prerequisites fail the selected suite. Check Xcode's console for the helper error.

## What a pass means

The [Swift tests](../Pickture/PicktureSMBTests/SMBCorrectnessTests.swift) run serially at loopback speed and with 500 ms added round-trip delay. Each case has a fresh mount, synthetic image and XMP, and a separate local SQLite journal. A second Samba client edits the sidecar outside the Mac's mount. The helper reads the resulting file directly on the server and checks that the XML parses. The tests compare its fields and digest with the engine and a reopened journal.

| Scenario | Required outcome |
| --- | --- |
| Merge | The local pick and external rating both survive, including the external Camera Raw exposure. |
| Conflict and review | A disputed rating leaves the file untouched. A further external edit requires another review. Confirming the local rating keeps the external label. |
| Deletion | An external deletion with a local edit pending recreates the sidecar with the local values. |
| Edit during write | Another local edit while the first outbound XMP write is paused survives along with the external field. |
| Journal recovery | A fresh sync engine recovers the pending edit and merges it with the latest disk version. |
| Disconnect | The relay drops the connection during the outbound write. Transparent recovery must leave the correct file. A surfaced error must preserve the prior file byte-for-byte and keep the edit in the journal. The helper remounts if needed before restart and retry. |

The relay recognizes a marker in the synthetic outbound XMP on this private loopback connection. The pause and disconnect tests require the relay to observe the write. Enforced SMB encryption can hide the marker and cause these cases to time out. Keep production share security settings unchanged.

Fixtures live under unique `/photos/SMB-Bench-<uuid>` directories. The helper unmounts on completion or EOF and removes only its own fixtures. If a run is forcibly stopped, check `mount` for the matching `/private/tmp/Pickture-SMB-*` mount. Unmount that exact path before removing its empty directory. Follow the setup guide for leftover server fixtures.

## Device acceptance

For changes affecting Files, document access or suspension, also open a disposable NAS folder through Files on a physical iPad. Make a local pick while another client changes the rating. Briefly disconnect Wi-Fi, reopen the folder after reconnecting and verify both fields from the other client. Repeat with competing ratings and verify a conflict appears before either rating is overwritten. The Mac suite exercises macOS SMB and engine restarts. Device permissions, app suspension and NAS-specific behavior still need this separate check.
