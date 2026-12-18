# Alejo staff app (Android)

The staff dashboard as a phone app: its own icon, full screen, tabs along the bottom, and push notifications under Alejo's name. It is a
Trusted Web Activity, so the screens are the website's (`website/app`) running in the phone's Chrome. **A website deploy updates the app**;
a new install is only needed when something in `mobile/android` changes. Phones need Android 7 or later with Chrome.

iPhones have no app yet: open the dashboard in Safari, then Share, "Add to Home Screen". It gets the same tabs and notifications.

## Signing in

In the app, every member of staff stays signed in until they sign out, so it belongs on a phone that one person keeps. The website in a
browser, and an app installed on a computer, keep the usual rule (signed out when closed). **If a phone is lost or someone leaves, remove
them on the Team page.** That cuts their access and notifications; a password reset may not sign the phone out.

## Build

```
python -I execution/build_android_app.py
```

Makes `mobile/dist/Alejo.apk` (to install directly) and `mobile/dist/Alejo.aab` (for Google Play).

## Before giving it to staff

1. Back up `mobile/android/alejo-release.keystore` and `.env` somewhere off this computer. Without both, phones that have the app cannot
   be updated.
2. Deploy the website: `python execution/deploy_vercel.py`. It publishes the dashboard the app opens, and
   `/.well-known/assetlinks.json`, which proves the app belongs to the site. Without that file the app shows the browser's address bar.
3. Send `Alejo.apk` to the phone, open it and allow the install.

## Google Play

Needs a Play developer account. Upload `Alejo.aab`. Play signs the app with its own key, so copy that key's SHA-256 (Play Console, App
integrity) into `.env` as `ANDROID_PLAY_SHA256`, then build and deploy the website again. Raise `versionCode` in
`android/app/build.gradle` for every upload.

The app is tied to `alejo-nine.vercel.app` and has the package name `app.alejo.staff`. Settle both before the first Play upload: the
package name can never change, and a new web address needs a new app version.

## Testing without the live site

```
python -I execution/build_android_app.py --url http://localhost:8077/app/index.html
cd website && python -m http.server 8077
adb reverse tcp:8077 tcp:8077
adb install -r mobile/dist/Alejo-test.apk
```

A test build shows the address bar, because a local server cannot prove it owns the app.
