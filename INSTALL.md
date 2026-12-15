# Install NoteGoose on iPad

[← Back to NoteGoose](README.md)

This guide covers installation with a **Mac or Windows PC**. The IPA includes a Quick Look thumbnail extension. Both the app and its extension need signing. The steps below use a third-party signing tool. The source on the main branch may include changes that are still awaiting a release.

[Install using macOS](#install-using-macos) · [Install using Windows](#install-using-windows) · [Renew or update](#renew-or-update)

You’ll also need an iPad running **iPadOS 18 or later**, a USB data cable, and an Apple Account. An Apple Pencil is optional.

NoteGoose comes as an **unsigned IPA**. Tapping it in Files won’t install it. Both guides use [Sideloadly](https://sideloadly.io/), a third-party tool that signs the app and installs it on your iPad.

Review Sideloadly’s [FAQ](https://sideloadly.io/faq) and [privacy policy](https://sideloadly.io/privacy) before deciding whether to use it. Never send us your password or verification codes.

> **Plan for renewal.** Check the expiry date of your signature after installation. Renew it before a class, trip, or exam if you’ll be away from your computer. Keep a separate copy of important notes somewhere you can access without NoteGoose.

## Install using macOS

1. From the [NoteGoose release](https://github.com/jiaqi-cai/NoteGoose/releases/latest), download the unsigned `.ipa` and `SHA256SUMS.txt` from the same release into a new folder. Leave the IPA intact.
2. To verify the download, open Terminal in that folder and run `grep '  NoteGoose-.*[.]ipa$' SHA256SUMS.txt | shasum -a 256 -c`. If the result doesn’t say `OK`, stop and download both files again.
3. On the [Sideloadly website](https://sideloadly.io/), choose **macOS**. Install and open Sideloadly.
4. Connect your iPad to your Mac with the USB cable and unlock the iPad. If prompted, tap **Trust** only if you recognize the Mac.
5. In Sideloadly, select your iPad and drag the `.ipa` file into the window. Enter your Apple Account email in the **Apple ID** field, click **Start**, and follow the sign-in prompts.
6. When installation finishes, [open NoteGoose on your iPad](#open-notegoose-on-your-ipad).

## Install using Windows

1. From the [NoteGoose release](https://github.com/jiaqi-cai/NoteGoose/releases/latest), download the unsigned `.ipa` and `SHA256SUMS.txt` from the same release into a new folder. Leave the IPA intact.
2. To verify the download, open PowerShell in that folder and run `Get-FileHash .\NoteGoose-*.ipa -Algorithm SHA256 | Format-List`. Compare the result with the IPA entry in `SHA256SUMS.txt`, ignoring capitalization. If they differ, stop and download both files again.
3. On the [Sideloadly website](https://sideloadly.io/), choose **Windows**. Follow the Windows prerequisites listed there, then install and open Sideloadly.
4. Connect your iPad to your PC with the USB cable and unlock the iPad. If prompted, tap **Trust** only if you recognize the PC.
5. In Sideloadly, select your iPad and drag the `.ipa` file into the window. Enter your Apple Account email in the **Apple ID** field, click **Start**, and follow the sign-in prompts.
6. When installation finishes, [open NoteGoose on your iPad](#open-notegoose-on-your-ipad).

## Open NoteGoose on your iPad

Tap NoteGoose on the iPad Home Screen. If iPadOS asks for another step, follow the message you see.

- **Untrusted Developer** — Open **Settings → General → VPN & Device Management**. Under **Developer App**, select the account you used to sign NoteGoose. Check that it’s yours before tapping **Trust**.
- **Developer Mode Required** — Open **Settings → Privacy & Security → Developer Mode**. Review the system warning. If you choose to enable it, restart the iPad and confirm when prompted.

Open NoteGoose again and [try your first notebook](README.md#your-first-notebook).

## Renew or update

> **Upgrading from 0.4.2 or earlier?** The working file format and local library schema changed in 0.5. Once a notebook has been saved as v16, NoteGoose 0.4.2 and earlier cannot open it. Updating to 0.5.3 from 0.5, 0.5.1 or 0.5.2 keeps the same format and library schema. Update all iPads that edit a shared notebook before resuming work.

If you see a storage warning, keep NoteGoose open and free up space until the warning clears. Before an update, wait for the latest edits to appear on this iPad, then [back up your library](README.md#sharing-and-backups) and save the backup outside the NoteGoose folder. Keep a separate copy of any important files stored elsewhere. If you use two iPads, update both before editing the same iCloud Drive notebook.

- **To renew**, use the same IPA. You can also configure automatic refresh in Sideloadly and check that your computer can reach the iPad.
- **To update**, verify the IPA against its matching checksum file.

Open Sideloadly and repeat steps 4–6 for [macOS](#install-using-macos) or [Windows](#install-using-windows). Use the **same Apple Account** and the **same app identifier** (Bundle ID). If you left the identifier at its default, keep that setting. Install over the existing app.

If the signature has already expired, **leave NoteGoose installed** and renew it first. Deleting the app can remove local notes. If a second NoteGoose icon appears, keep both copies until you’ve located and backed up your notebooks.

See the [Sideloadly FAQ](https://sideloadly.io/faq) for help with device detection, signing errors, and automatic refresh.
