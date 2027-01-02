# Changelog

## [0.2.0](https://github.com/AndrewLemons/orchestrion/compare/v0.1.6...v0.2.0) (2027-01-02)


### ⚠ BREAKING CHANGES

* move to the Orchestrion app identifier ([#47](https://github.com/AndrewLemons/orchestrion/issues/47))
* rename the project to Orchestrion ([#46](https://github.com/AndrewLemons/orchestrion/issues/46))
* Independent playback and new downloads require the protocol 3 companion, targeting Music Assistant 2.10.9. Complete lossless files now use FLAC in MP4. Existing native FLAC downloads remain playable until a validated replacement is available; ordinary servers retain Sendspin fallback.

### Features

* **carplay:** browse and play music from the car's screen ([#33](https://github.com/AndrewLemons/orchestrion/issues/33)) ([1ab2b39](https://github.com/AndrewLemons/orchestrion/commit/1ab2b392cdfc2d270e467e0b8f39052d1e7ffd94))
* **carplay:** turn on CarPlay for iPhone builds ([#35](https://github.com/AndrewLemons/orchestrion/issues/35)) ([728a6de](https://github.com/AndrewLemons/orchestrion/commit/728a6dee1efe338bbecc3a0903c74ebf902e1b76))
* create and manage playlists, and match the volume slider to the scrubber ([#45](https://github.com/AndrewLemons/orchestrion/issues/45)) ([be7430b](https://github.com/AndrewLemons/orchestrion/commit/be7430b8d8208705ecde5458f2b9bcb1a7be6244))
* **ios:** control speakers from the Lock Screen when the system's player can't ([#41](https://github.com/AndrewLemons/orchestrion/issues/41)) ([91de102](https://github.com/AndrewLemons/orchestrion/commit/91de1027b53e430bc521a53da356c72063abafae))
* move to the Orchestrion app identifier ([#47](https://github.com/AndrewLemons/orchestrion/issues/47)) ([c141fd2](https://github.com/AndrewLemons/orchestrion/commit/c141fd246a25be29ad961790d54f65d6cd5272c5))
* polish playback, controls, and library ([#12](https://github.com/AndrewLemons/orchestrion/issues/12)) ([d4ac6ba](https://github.com/AndrewLemons/orchestrion/commit/d4ac6bad0dde8a3d5859ec2c9e74fbdc83260857))
* rename the project to Orchestrion ([#46](https://github.com/AndrewLemons/orchestrion/issues/46)) ([ccea476](https://github.com/AndrewLemons/orchestrion/commit/ccea476ae02d704d45a041a3fd9c242fece76753))
* **server:** support Music Assistant 2.11.3 ([#30](https://github.com/AndrewLemons/orchestrion/issues/30)) ([4c3855d](https://github.com/AndrewLemons/orchestrion/commit/4c3855d8bd0a144dbf7f35b9e232bb6cb7242d8c))
* stay signed in, change servers in place, and show artwork for remote speakers ([#32](https://github.com/AndrewLemons/orchestrion/issues/32)) ([29f6fb7](https://github.com/AndrewLemons/orchestrion/commit/29f6fb7b8083005357bd24f0f110cb3fc9a6ffc4))


### Bug Fixes

* **ios:** keep Lock Screen controls and artwork working for speakers ([#40](https://github.com/AndrewLemons/orchestrion/issues/40)) ([9c5c7cf](https://github.com/AndrewLemons/orchestrion/commit/9c5c7cf6fffcb2808265291d8dc055d82909afbc))
* **ios:** make Lock Screen controls for speakers more reliable ([#36](https://github.com/AndrewLemons/orchestrion/issues/36)) ([cd2b2f5](https://github.com/AndrewLemons/orchestrion/commit/cd2b2f508386b59cd566777acfb7de4d85412502))
* **ios:** show artwork on the Lock Screen as soon as a song changes ([#38](https://github.com/AndrewLemons/orchestrion/issues/38)) ([e1d680d](https://github.com/AndrewLemons/orchestrion/commit/e1d680da1afa058679785ceaabbba9b90b1c8c85))
* **ios:** show artwork on the Lock Screen card ([#42](https://github.com/AndrewLemons/orchestrion/issues/42)) ([7f5e9e1](https://github.com/AndrewLemons/orchestrion/commit/7f5e9e1d4b4ad1daa950bb0feadfd7b44cc5546f))
* **ios:** show artwork on the speaker card and switch to it at once ([#44](https://github.com/AndrewLemons/orchestrion/issues/44)) ([42104bd](https://github.com/AndrewLemons/orchestrion/commit/42104bdffa01c1c6b52ef279f89125b22a633a5e))
* **ios:** show one Lock Screen player, and keep it readable while locked ([#43](https://github.com/AndrewLemons/orchestrion/issues/43)) ([6a54ff0](https://github.com/AndrewLemons/orchestrion/commit/6a54ff041043820382201553378a14b1e51b489b))
* **ios:** stop interrupting Lock Screen artwork while it loads ([#39](https://github.com/AndrewLemons/orchestrion/issues/39)) ([f9fba44](https://github.com/AndrewLemons/orchestrion/commit/f9fba44291b0bcad1946783acc2a4a6182cb5b72))
* **playback:** prevent CarPlay audio route disruptions ([#18](https://github.com/AndrewLemons/orchestrion/issues/18)) ([15cc04d](https://github.com/AndrewLemons/orchestrion/commit/15cc04d16b863c12fc7afb5d68142eb13a911c2a))
* **release:** don't add builds to internal TestFlight groups through the API ([#17](https://github.com/AndrewLemons/orchestrion/issues/17)) ([52801a8](https://github.com/AndrewLemons/orchestrion/commit/52801a8c4b03b825f31638b20204a426fe720d04))
* **release:** finish uploads when Xcode replaces a new signing profile ([#49](https://github.com/AndrewLemons/orchestrion/issues/49)) ([cfccb82](https://github.com/AndrewLemons/orchestrion/commit/cfccb82d247ee52f3226961fadcb247f04857fb0))
* stop a crash when returning to the app ([#37](https://github.com/AndrewLemons/orchestrion/issues/37)) ([2c339ee](https://github.com/AndrewLemons/orchestrion/commit/2c339eea9439ce14f584eb838819fd2212fb5045))

## [0.1.6](https://github.com/AndrewLemons/music-assistant-one/compare/v0.1.5...v0.1.6) (2026-10-21)


### Bug Fixes

* **playback:** preserve prepared audio across queue changes ([cc845fd](https://github.com/AndrewLemons/music-assistant-one/commit/cc845fd67cbd39c31890e96c270017bf0b24485b))

## [0.1.5](https://github.com/AndrewLemons/music-assistant-one/compare/v0.1.4...v0.1.5) (2026-10-21)


### Features

* speed up playback and fix music navigation ([#7](https://github.com/AndrewLemons/music-assistant-one/issues/7)) ([23e658a](https://github.com/AndrewLemons/music-assistant-one/commit/23e658aeaca8d0a875f903d27d011310ecc748d9))

## [0.1.4](https://github.com/AndrewLemons/music-assistant-one/compare/v0.1.3...v0.1.4) (2026-10-21)


### Features

* **server:** publish companion image for Music Assistant 2.10.7 ([ec107e3](https://github.com/AndrewLemons/music-assistant-one/commit/ec107e3879c5851c476bf05139104092f2ff3a56))

## [0.1.3](https://github.com/AndrewLemons/music-assistant-one/compare/v0.1.2...v0.1.3) (2026-10-21)


### Features

* **playback:** add persistent device queues and offline audio storage ([eea1e01](https://github.com/AndrewLemons/music-assistant-one/commit/eea1e013d69c5435be238534ec598c3bb8612acf))
* **player:** refresh playback and library experience ([0813d4e](https://github.com/AndrewLemons/music-assistant-one/commit/0813d4e5e97a609dbbc330ca8bbe31fe7a731f30))
* **player:** unify device listening, downloads, and synchronized playback ([ac4dfc5](https://github.com/AndrewLemons/music-assistant-one/commit/ac4dfc54e4e0975a706309905cb200d1602d0948))
* **server:** add optional authenticated audio companion ([6b5d063](https://github.com/AndrewLemons/music-assistant-one/commit/6b5d063c742f51323d931bd1606abc038b39b848))


### Bug Fixes

* **playback:** harden offline advancement and download recovery ([ed8424e](https://github.com/AndrewLemons/music-assistant-one/commit/ed8424e392fa1d06b2426c5be01804436e99e4ee))

## [0.1.2](https://github.com/AndrewLemons/music-assistant-one/compare/v0.1.1...v0.1.2) (2026-09-28)


### Features

* add collection browsing, library actions, and queue reordering ([ff3235e](https://github.com/AndrewLemons/music-assistant-one/commit/ff3235e7daddc674fb80be3aecfcc65e713dd905))
* add searchable paginated playlist picker with artwork ([f1dab3c](https://github.com/AndrewLemons/music-assistant-one/commit/f1dab3c92385d28e23ba641781ff66fcc6eb8c1a))
* organize settings into native grouped screens ([ea1c41e](https://github.com/AndrewLemons/music-assistant-one/commit/ea1c41e0ca539ef309920a6ca8345b7aebc12f23))
* prepare app and review server for App Store review ([9d5ac33](https://github.com/AndrewLemons/music-assistant-one/commit/9d5ac3329a78c0ebbbd293d850db27b65414d456))


### Bug Fixes

* **artwork:** preserve queue images and retry remote artwork loading ([17dd7e2](https://github.com/AndrewLemons/music-assistant-one/commit/17dd7e2e790e2bd6d8c2fed89f5b358f0c91a3f2))
* center collection play buttons and restore library styling ([fc0c257](https://github.com/AndrewLemons/music-assistant-one/commit/fc0c25713c173c24427290be0b395d9fd5aa37bb))
* isolate collection navigation and nested music actions ([ee52fb0](https://github.com/AndrewLemons/music-assistant-one/commit/ee52fb0b79cf1abc5fe9a44cf475a8d95f9b0580))
* **playback:** restore local audio safely after interruptions ([282672c](https://github.com/AndrewLemons/music-assistant-one/commit/282672c611c322a257322b2ae7dc6d8fca0a0785))
* **players:** serialize volume updates and select this device directly ([4165665](https://github.com/AndrewLemons/music-assistant-one/commit/4165665b5e381e6e7d3962dd77ab6a15aaf3b8ab))

## [0.1.1](https://github.com/AndrewLemons/music-assistant-one/compare/v0.1.0...v0.1.1) (2026-09-23)


### Features

* **app:** build native SwiftUI library and multiroom playback client ([02c5d23](https://github.com/AndrewLemons/music-assistant-one/commit/02c5d23cf5e0fa3a8979b2ffc29f4f902b0680b7))
* **app:** persist Sendspin and recover offline sessions with responsive controls ([5d092b8](https://github.com/AndrewLemons/music-assistant-one/commit/5d092b8ada8f8c8e980c406a6bed6a000e094ba3))
* **core:** add authenticated Music Assistant client and protocol tests ([b3ecc0f](https://github.com/AndrewLemons/music-assistant-one/commit/b3ecc0fc9e63107a306200e942c79d09d2a87a0f))
* **core:** add cancellable library and search pagination ([39ed705](https://github.com/AndrewLemons/music-assistant-one/commit/39ed705f0fed1d389e90d520c3d82bf3faf96640))
* **library:** load library and search results as you scroll ([e99edde](https://github.com/AndrewLemons/music-assistant-one/commit/e99edde7c4bcc918635c0bf20b16280716251c6b))
* **playback:** add clock-aware optimistic queue predictions ([63f288f](https://github.com/AndrewLemons/music-assistant-one/commit/63f288fe66b101b5ab24655095bb1bb1770c49d7))
* **playback:** add native controls for selected remote players ([f2cb94e](https://github.com/AndrewLemons/music-assistant-one/commit/f2cb94e22f3667f3c3cc2f14df4faeda1d819b99))
* **player:** add immersive Mac playback and unified transport controls ([bf2eff6](https://github.com/AndrewLemons/music-assistant-one/commit/bf2eff64fa8b974b01c5b6bad50068a79ffd0bcf))
* **player:** derive now playing background from album artwork ([5f1e6ef](https://github.com/AndrewLemons/music-assistant-one/commit/5f1e6efe322d62d022d0ec78551bada209b2e5f9))
* **ui:** refine setup fields and keyboard navigation ([749454b](https://github.com/AndrewLemons/music-assistant-one/commit/749454be5575fed117b618aa7af020f972fdc416))
* **ui:** reshape library navigation and add search filters ([3425b11](https://github.com/AndrewLemons/music-assistant-one/commit/3425b116b174f33e67ce1bfe6f380cf572ee23d5))


### Bug Fixes

* **ios:** normalize remote player artwork for NowPlaying ([a1a72a2](https://github.com/AndrewLemons/music-assistant-one/commit/a1a72a2ca91f465dbbafa0d10d0c418e97343179))
* **ios:** use valid playback audio session options ([4fa8041](https://github.com/AndrewLemons/music-assistant-one/commit/4fa804127bd0ce383bf01d19cdbf023e5ca84c0e))
* **macos:** remove inherited spacing below search filters ([79149e6](https://github.com/AndrewLemons/music-assistant-one/commit/79149e665a8cd04851b200f6bfb42f81b1b63f06))
* **playback:** restore Sendspin compatibility and prevent artwork crashes ([e48d14b](https://github.com/AndrewLemons/music-assistant-one/commit/e48d14bbb2af141911237636ded17fb09289b4c3))
* **playback:** retain server resume position while paused ([c71ec3f](https://github.com/AndrewLemons/music-assistant-one/commit/c71ec3f4cb5cf56356868b80c67d40b0039fba2f))
* **players:** respect visibility settings for app and local players ([23bbcdb](https://github.com/AndrewLemons/music-assistant-one/commit/23bbcdb3ca86e14e6b2534357b2aace1addcb526))
* **security:** default hostnames with explicit ports to HTTPS ([88be3d3](https://github.com/AndrewLemons/music-assistant-one/commit/88be3d304268295de6ee1cb13721a90ecf34c1f9))
* **tooling:** stabilize generated scheme and narrow secret-scan exception ([520a92d](https://github.com/AndrewLemons/music-assistant-one/commit/520a92d93d225880a96b4caac3765db246b22182))
* **ui:** float desktop playback bar over scrollable content ([c7ab8ec](https://github.com/AndrewLemons/music-assistant-one/commit/c7ab8ec18b42d017339b14874303c6923682abc7))
* **ui:** preserve browsing state and polish adaptive layouts ([e89d6ab](https://github.com/AndrewLemons/music-assistant-one/commit/e89d6abb611b6c24d3440337438160fa082dadea))
* **ui:** slim volume sliders and remove tick marks ([1ba17ed](https://github.com/AndrewLemons/music-assistant-one/commit/1ba17ed3d115ab30d649424f5e7ce68a36e2c8c7))
