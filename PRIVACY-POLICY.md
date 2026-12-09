# ClipKeep — Privacy Policy

DRAFT — prepared Fri Nov 27, 2026 for Femi's review; audit
corrections (P1–P4 from FULL-AUDIT-2026-11-29) applied Dec 3, 2026.
PUBLISHED Dec 3, 2026 at
https://femisowems.github.io/clipkeep/privacy.html (GitHub Pages,
source docs/privacy.html on main) — that URL goes into the Google
consent screen. MOVED Dec 9, 2026 to
https://clipkeep.starterdev.com/privacy (the ClipKeep website,
repo clipkeep-website); the old Pages URL now redirects there.
Every statement below was checked against the deployed system; do
not publish a claim the app doesn't keep.

---

# Privacy Policy for ClipKeep

_Last updated: December 3, 2026_

ClipKeep is a clipboard manager for macOS, made by StarterDev
(Femi Sowemimo). This policy explains what information ClipKeep
handles, in plain language.

## The short version

- Used without an account, ClipKeep is **local-only**: we collect
  nothing, and no clip content is sent anywhere. (The app does make
  two kinds of network requests on its own — link previews and
  update checks — explained below; neither sends clip content to
  us.)
- Sync ("ClipKeep Cloud") is **opt-in**. If you create an account
  and turn sync on, the clips in your history — except clips
  detected as secrets, which never sync — are stored on our servers
  so your devices can share them. That is the only reason they are
  there.
- We do not sell your data, show ads, or use third-party analytics
  or tracking.

## What stays on your Mac

Your clipboard history (text, links, images, file references, and
colours you copy), your settings, and your boards live in the app's
local storage on your Mac. Copies macOS marks as concealed or
transient (for example, passwords copied from password managers),
and copies apps mark as auto-generated, are never captured at all.

## Network requests the app makes

Even without an account, ClipKeep makes two kinds of requests:

- **Link previews.** When you copy a link, ClipKeep fetches that
  page — and its preview image — directly from the site you copied
  the link from, to show the page's title and image on the card.
  That site (and its image host) receives the request from your
  Mac, as if you had visited it. No clip content is sent to us.
- **Update checks.** ClipKeep checks GitHub — which hosts the
  app's update feed and releases — to learn whether a newer
  version exists, and downloads updates from there.

## If you use ClipKeep Cloud (accounts + sync)

Creating an account is optional. If you do:

- **Account information.** Your email address and a user identifier,
  managed by Amazon Cognito. You sign in with Google or with a
  one-time code sent to your email — ClipKeep never sees or stores
  a password.
- **Synced clips.** When sync is on, your clips sync as a whole —
  there is no per-clip selection, and turning sync on includes the
  history already in the app (clips detected as secrets are the one
  exception: they never sync). Each synced clip can include text,
  links, image files, the recognized text of image clips (OCR),
  file names and sizes (not file contents), colours, the name and
  bundle identifier of the app each clip was copied from,
  timestamps, and pin/board assignments — stored in Amazon
  DynamoDB and Amazon S3 in the United States (AWS us-east-1),
  under your account only.
- **Device identifier.** A random identifier for each device you
  sign in on, used to order changes between your devices.

Sync can be turned off at any time in Settings; the app then goes
back to being local-only.

## Deleting your data

- Deleting a clip on any synced device deletes it everywhere;
  deletion markers are kept for 30 days so all your devices can
  learn of the deletion, then expire automatically.
- **Delete Account** (in the app's account settings) deletes your
  account, every synced clip and image, and your user record from
  the live service. This cannot be undone. Copies held in AWS's
  automatic point-in-time recovery backups expire within 35 days.
  Your local history on your Mac is not touched — deleting it is
  up to you, in the app.

## Who else is involved

- **Amazon Web Services** hosts the account system and synced data.
- **Google** provides the optional Google sign-in; if you use it,
  Google shares your email address and name with the account system.
- **GitHub** hosts the app's update feed and release downloads.
- We do not share your information with anyone else, except if
  required by law.

## Children

ClipKeep is not directed at children under 13, and we do not
knowingly collect their information.

## Changes to this policy

If this policy changes materially, we will update the date above and
note the change here before it takes effect.

## Contact

Questions about this policy or your data: femi@starterdev.com
