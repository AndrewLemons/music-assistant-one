# CarPlay

The CarPlay app has four tabs: **Home** (the same shelves as on iPhone), **Playlists**, **Library** (Recently Added, Artists, Albums, Songs, Radio), and **Downloaded**. Choosing a song plays it with the rest of its list and opens Now Playing, which adds Shuffle, Repeat, Favorites, and Playing Next to the system's controls.

- Music chosen in CarPlay always plays on **This Device**, whichever speaker is selected in the app.
- CarPlay can launch the app without its iPhone window, so both share `AppModel.shared`. `CarPlaySceneDelegate` connects the car's screen and `CarPlayController` builds its templates.
- Without a connection, downloaded music and the cached library that can still play remain available.
- Lists stop at 500 items, or fewer where the system limits them. CarPlay doesn't offer search to audio apps.

## Turning it on

Apple must approve the **CarPlay audio** entitlement for an app before it appears on a car's screen. Until then, builds for devices work normally without CarPlay.

1. The Apple Developer account holder requests the entitlement at <https://developer.apple.com/contact/carplay/>, choosing the audio category.
2. Once granted, enable **CarPlay Audio App** for the app's identifier in Certificates, Identifiers & Profiles.
3. In `Config/Version.xcconfig`, set `ONE_IOS_ENTITLEMENTS = App/Resources/CarPlay.entitlements`.

Changing step 3 before the approval makes device builds and TestFlight delivery fail to sign. To try it with your own team, set the value in `Config/Signing.local.xcconfig` instead.

## Testing

The simulator needs no approval; its builds always include the entitlement. Run the app from Xcode, then open a CarPlay display for the simulated iPhone. CarPlay needs a signed build, so `CODE_SIGNING_ALLOWED=NO` hides the app there.

Check before a release that enables it:

1. Connect with the iPhone app closed. Home should fill in without opening the app on the phone.
2. Play from each tab, skip, shuffle, and open Playing Next and the album from Now Playing.
3. Lose the connection. Downloaded music should keep playing and be easy to find.
4. Sign out on the iPhone. CarPlay should explain how to sign in.
