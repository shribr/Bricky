# Bricky — Privacy Policy

**Last updated:** December 2026

Bricky ("the App", "we", "us") is a LEGO® companion app for iPhone and iPad. We
built Bricky to be private by design: nearly everything happens on your device,
we do not require an account, and we do not sell or share your personal data.
This policy explains what is and isn't collected, and the choices you have.

## 1. Summary

- No account or sign-up is required to use the App.
- Brick and minifigure scanning runs on-device with Core ML by default. Photos
  leave your device only when you use a feature that needs online
  identification (see section 3), and they are not linked to you.
- We do not operate servers that store your personal data or your photos.
- No advertising, no ad tracking, no third-party analytics SDKs.
- Optional iCloud Sync stores your data in **your** personal Apple iCloud
  account, not ours.
- Purchases are handled by Apple; we never see your payment details.

## 2. Data We Collect

Bricky collects minimal data:

- **Camera images** — Processed on-device for brick and minifigure scanning.
  Images are not retained except as scan history you choose to keep on your
  device. Some optional features send a photo off the device for identification
  or 3D modeling; section 3 lists exactly which ones.
- **Photo library images** — Only the images you explicitly choose to import are
  read, and only on-device.
- **Location (optional)** — If you enable scan geo-tagging, approximate
  coordinates are attached to a scan so you can remember where pieces were found.
  Coordinates are stored only on your device and are never sent to us.
- **Anonymous analytics (opt-in)** — If you opt in, the App records anonymous
  usage events (e.g., a scan started, a build viewed) to improve features. No
  names, emails, contacts, or precise location are included.
- **Subscription / purchase status** — Managed by Apple via StoreKit. We receive
  only an entitlement (Pro or free); Apple processes all payment information.
- **iCloud content (optional)** — If you enable iCloud Sync, inventories and
  settings are stored in your personal iCloud account.

## 3. On-Device AI and Online Identification

Pile scanning and minifigure scanning use on-device Core ML models and
pre-computed embeddings bundled with the App, and work fully offline. Photos
leave your device only in these cases:

- **Scan One Brick (Brickognize).** When you use Scan One Brick, the photo of
  the single brick you capture is sent to Brickognize (brickognize.com), an
  online LEGO® part recognizer, to identify it. This happens only when the
  scanner is set to **Assisted** mode in Settings → Scanning; the default mode,
  Offline First, never sends photos. Assisted mode also lets the minifigure
  scanner send a cropped photo of the figure to Brickognize when the on-device
  result is uncertain.
- **Cloud AI 3D models (Pro, optional).** If you choose Cloud AI in
  Settings → 3D Reconstruction, the photos of the build you are modeling are
  sent through our cloud service to a third-party 3D-model provider to create
  the model. Our service passes them through and does not keep them.

These photos are sent without your name, account, email, or any device or
advertising identifier, so they are not linked to you. Like any internet
request, the receiving service sees your device's IP address. What Brickognize
or the 3D-model provider keeps is governed by their own privacy policies. To
keep every photo on your device, use Offline First or Strict Offline mode and
the On-Device 3D option.

## 4. Community Features (Not Currently Offered)

The App does not currently offer community or social features. You cannot
publish posts, builds, comments, profiles, or follows, and the App does not
collect or publish any such content. If we offer community features in a future
version, we will update this policy before they become available.

## 5. Children's Privacy (COPPA)

Bricky is intended to be safe for all ages. We do not knowingly collect personal
information from children under 13. The App requires no account, has no
advertising or ad tracking, and shares no data with third parties for marketing.

## 6. Data Storage

Inventories, scan history, and favorites are stored locally on your device. With
iCloud Sync enabled, that data is additionally stored in your personal Apple
iCloud account. We do not operate servers that store your personal data.

## 7. Third-Party Services

- **Apple StoreKit** — In-app purchase processing.
- **Apple iCloud / CloudKit** — Optional, user-controlled sync.
- **Brickognize** — Online LEGO part and minifigure recognition, used only in
  Assisted mode (see section 3).
- **3D-model provider** — Cloud AI 3D models, used only when you choose Cloud AI
  (see section 3).

No advertising networks, social-media SDKs, or third-party analytics providers
are integrated.

## 8. Your Choices

- Opt out of analytics at any time in **Settings**.
- Keep all photos on your device by choosing **Offline First** or **Strict
  Offline** in **Settings → Scanning**, and **On-Device** in **Settings → 3D
  Reconstruction**.
- Delete scan history in **Settings**.
- Disable iCloud Sync at any time in **Settings**.
- Remove all local data by deleting the App; iCloud data can be managed in iOS
  Settings → iCloud.

## 9. Changes

We may update this policy as the App evolves. Material changes will be reflected
by the "Last updated" date above.

## 10. Contact

Privacy questions or data requests: privacy@bricky.app

LEGO® is a trademark of the LEGO Group, which does not sponsor, authorize, or
endorse this app.
