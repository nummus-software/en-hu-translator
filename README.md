# Family Translator

A small, native SwiftUI app for a Hungarian–English family conversation. Runs on **iPhone, iPhone Duo, iPad (iOS 17+) and Mac (macOS 14+)**, with an **Apple TV host/viewer (tvOS 17+)**. Both languages are listened to continuously; there is no language toggle or push-to-talk button. Translations appear in one compact, chronological transcript. The layout follows the available window size and safe areas in portrait, landscape, and on iPhone Duo.

## Run it

1. Open `FamilyTranslator.xcodeproj` in Xcode.
2. Choose **FamilyTranslator-macOS** → **My Mac**, or **FamilyTranslator-iOS** → an iPhone/iPad simulator or device.
3. For a physical iPhone/iPad, select your Apple development team in the target's **Signing & Capabilities** settings and choose a unique bundle ID if necessary.
4. Run. Open the app's Settings, paste **your own OpenAI API key**, and tap **Done**.
5. Tap **Start listening**, allow microphone access, and put the device where it can hear everyone. Tap **Stop listening** when finished.

Your API project needs access to **GPT-Live 1.1** and available API billing. A ChatGPT subscription alone is not an API key. The key stays in that device's Keychain; it is never embedded in the project or automatically copied to another device. A key saved on an iPhone is not available on the Mac. This direct connection is intended for your personal app with your own key. A publicly distributed service should supply short-lived client credentials through a server instead of distributing a shared project key.

The in-app scanner requests Camera access only when opened. It reads Family Translator invitation codes locally, rejects unrelated codes, and stops the camera when dismissed or backgrounded. It never records audio or sends camera images to the relay.

The app keeps the display awake while listening, connecting, reconnecting or reading a shared room. Stopping solo listening restores normal auto-lock. On iPhone/iPad, keep the app visible: going into the background stops recording and leaves the nearby room.

## Share a conversation with a QR code

1. On an iPhone, iPad or Mac, open **Nearby conversation** and choose **Create nearby room**. Or choose **Create conversation** on Apple TV.
2. Guests can use **Nearby conversation → Scan QR code** inside the iPhone, iPad or Mac app, use their phone camera, or open **Share invitation**. The in-app scanner joins immediately if a name is saved; otherwise it asks for a name. With version **1.0 (6) or later** installed, Apple's Universal Links open the native app's **Join conversation** screen. Otherwise the same invitation opens [Family Translator on the web](https://family-translator.cooperative-code.workers.dev/).
3. Guests enter their name when asked and join. Reading and contributing audio need **no account or API key**.
4. For an Apple TV-created room, one joined iPhone or Mac must tap **Start translating** using its own OpenAI key. If no key is saved, **Set up translation** opens Settings. Other phones can then start their own microphones, or explicitly choose **Take microphone** to pause the others. The TV never captures audio or connects to OpenAI.
5. Keep the room host and translation device open. Microphones start muted; backgrounding a mobile app stops its participation. **Stop web sharing** invalidates its QR link; ending the host room closes all connections.

The existing 12-character code still joins from the native apps and Apple TV. Native peers use Bonjour and TLS on the same local network; QR guests use HTTPS/WebSockets through Cloudflare and can join from another network, in either the app or a browser. Rooms support **eight devices in total**, including the host.

In a phone/Mac-created room, the host handles translation. In a TV-created room, the TV coordinates membership, transcript history and audio forwarding; the explicitly selected phone/Mac opens the OpenAI session for the active microphone. Losing that translation device mutes the microphone until another device volunteers. The OpenAI key stays on the device that provides translation and is never sent to the TV, Cloudflare or other guests.

Treat the QR code and invitation link as private: anyone who has the live invitation can join. Web invitations contain a random 256-bit guest secret in the URL fragment, which is not part of the HTTP page request. Cloudflare checks a hashed secret before accepting a socket, gives each guest a separate identity, and never stores audio or transcript history. Temporary room metadata and token hashes are removed when the host disconnects or after six hours. If the web connection drops, create a fresh invitation. Local-network guests can continue separately.

Each device has its own named audio stream, and several microphones can be active at once. The app continuously hears and translates intelligible speech on those streams, and shows each stream's owner's name with its captions. It does **not** compare voices to registered people or automatically decide which nearby phone belongs to a voice. If two phones pick up the same conversation, the same speech may appear twice. Use **Take microphone** as an optional fallback: it pauses the other microphones while preserving their earlier captions. People can start a normal microphone again afterwards. Keep phones near their owners; the host retains a bounded recent transcript for late joiners. Every active microphone adds API usage, including quiet time.

### Android and Windows

Open the shared QR invitation on Android or Windows in Chrome or Edge. The browser joins the same room as the Apple apps and TV, displays the named captions, and offers both **Start microphone** and **Take microphone**. Use the browser's **Install app** option to add Family Translator to the home screen or desktop. If already installed, open it and paste the current invitation into the start screen. The invitation changes when the host starts a new web room, and the app needs a network connection. A phone or Mac running the native app still hosts translation with its OpenAI key; the Android/Windows app is a room participant, not the translation provider. Browser microphone access requires HTTPS and permission. This integration is a PWA, not a native Android package or Windows executable.

### Show the conversation on any screen

When a phone or Mac hosts a room, choose **Share big-screen link** and open that link on a laptop or TV browser. Select **Show conversation** to see large, named translations. This screen does not ask for microphone access; people speak through their own phones. A laptop's browser tab can also be mirrored to a compatible TV. The display uses one of the room's eight participant places, and the host phone or Mac must remain open. The separate `/screen/` link opens in the browser, while the regular QR invitation still opens the installed iOS app when available. Treat either link as private because it grants access to the live conversation.

This is the first step toward a phone-only installation. Android can currently join and speak through the installable web app, but a native iPhone or Mac must still host translation. Letting Android start a room and provide translation requires moving room coordination and short-lived API credentials behind a cross-platform service; a website display link alone does not enable that.

For macOS development, use Apple Development signing. Ad-hoc signing can make macOS local-network permission tracking unreliable. macOS may ask permission for the signed update to access data created by the earlier local build.

## Apple TV viewer

Choose **FamilyTranslator-tvOS** in Xcode. On TV, choose **Create conversation** to show a QR invitation and room code. Join using version 1.0 (7) or later on an iPhone or Mac and tap **Start translating**. This selects that device to translate and starts its microphone. If needed, **Set up translation** opens its OpenAI key settings. The TV shows the shared captions in one large transcript. **Hide QR** makes more space for text; **Pause scrolling** and **Follow live** control automatic scrolling.

The TV can also join a phone/Mac-created nearby room using its code. It needs **no API key, account setup or microphone access**, whether creating or joining. It only coordinates and displays the room; a phone or Mac translates. Keep the TV app and translation app open. The TV stays awake while active; leaving it ends a TV-hosted room or disconnects a joined viewer.

The tvOS Release target uses the same bundle ID as iOS so both platforms belong to the existing Family Translator app in App Store Connect. For a simulator-only build on a Mac where another simulator has already used that identifier, an isolated `PRODUCT_BUNDLE_IDENTIFIER=uk.co.familytranslator.tvdebug` avoids the local simulator discovery conflict observed during verification. This override is not used for distribution.

## TestFlight release

The iOS target is signed by **Simon Skinner** (team `SUR6QUSSV6`). Version **1.0 (8)** adds the in-app room QR scanner. It was uploaded on **28 November 2026** and verified as **Testing** in the [Internal TestFlight group](https://appstoreconnect.apple.com/teams/80fb4329-82ad-4e69-9bb1-62091eb4045d/apps/6840325429/testflight/groups/e9c1f1f6-3372-4b6a-82ff-9f607c00bb40/builds), with testing instructions saved and three testers. Apple TV **1.0 (7)** remains compatible and available in the same group. The signed Mac update is available at `dist/FamilyTranslator-macOS.zip`. Physical camera scanning and live OpenAI speech are not verified.

The web microphone fix is live: browser audio acknowledgments now match the native UUID format, and queued audio is combined into larger packets to tolerate normal round-trip delay. Reload existing browser tabs and rejoin to receive it.

The release retains Universal Links with web fallback, Apple TV hosting, nearby and web guests, the microphone crash fix, 20-point default transcript, and keep-awake while listening or reconnecting. Install or update Family Translator through TestFlight on the Apple TV.

Archive a subsequent build after increasing `CURRENT_PROJECT_VERSION` in `project.yml` and regenerating the project:

```sh
xcodebuild -project FamilyTranslator.xcodeproj \
  -scheme FamilyTranslator-iOS -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$PWD/build/TestFlight/FamilyTranslator-iOS.xcarchive" \
  -derivedDataPath "$PWD/build/release-ios" \
  -IDEBuildLocationStyle=Unique -allowProvisioningUpdates archive
```

The build-location override keeps the archive independent of machine-wide custom Xcode paths. Open the archive in Xcode Organizer and distribute through App Store Connect. `Configuration/ExportOptions.plist` also supports exporting an App Store package with automatic signing.

A tvOS archive can be created before signing when no physical Apple TV is registered for development. Xcode then applies the distribution signature during export:

```sh
xcodebuild -project FamilyTranslator.xcodeproj \
  -scheme FamilyTranslator-tvOS -configuration Release \
  -destination 'generic/platform=tvOS' \
  -archivePath "$PWD/build/TestFlight/FamilyTranslator-tvOS.xcarchive" \
  -derivedDataPath "$PWD/build/release-tvos" \
  -IDEBuildLocationStyle=Unique CODE_SIGNING_ALLOWED=NO archive
xcodebuild -exportArchive \
  -archivePath "$PWD/build/TestFlight/FamilyTranslator-tvOS.xcarchive" \
  -exportPath "$PWD/build/TestFlight/tvOS-signed" \
  -exportOptionsPlist Configuration/ExportOptions.plist \
  -allowProvisioningUpdates
```

The exported package is signed by the selected team's Apple Distribution certificate. Upload using Xcode Organizer or export with `destination` set to `upload`.

The bundled privacy manifest declares app-only UserDefaults access for reading preferences. The app uses Apple's networking and Keychain encryption; the build declares no non-exempt encryption.

## Reading together

- English and Hungarian translations share one scrolling transcript, with small **EN** and **HU** markers.
- The default text is 20 points, with compact line spacing and controls to leave more room for conversation. **Settings → Text size** adjusts it from 80% to 180% and respects Dynamic Type.
- Translations are shown by default. Enable **Show original speech too** for additional context.
- Drag the transcript to read earlier text. Tap **Follow live** to resume automatic scrolling.
- The conversation menu can **copy** the current text or **clear** it. Text is held in memory, not saved automatically. The most recent 1,500 transcript fragments are retained; a notice appears if earlier text has been removed.

For the best results, let one person speak at a time. Both directions are enabled together; a shared microphone cannot reliably separate people talking over one another. Translations stream phrase by phrase, with some delay. The language marker for a very short or ambiguous fragment may change as more context arrives. Names, idioms, and overlapping speech need real-world checking.

## OpenAI connection

Verified against the official API documentation on **28 November 2026**:

- Model: [`gpt-live-1.1`](https://developers.openai.com/api/docs/models/gpt-live-1.1).
- [WebSocket](https://developers.openai.com/api/docs/guides/voice-websockets?api=live): `wss://api.openai.com/v1/live/sessions`; Bearer authentication; `session.start` followed by `session.started` before streaming audio.
- Input: `session.input_audio.append`, raw **24 kHz, mono, signed 16-bit little-endian PCM**, resampled from the microphone's actual hardware format using `AVAudioConverter`. Silence is streamed too.
- Captions: independent `session.input_transcript.delta` and `session.output_transcript.delta` streams. Original text, spaces, repetition and timestamps are preserved; display groups use transcript timing rather than network arrival time.
- GPT-Live is instructed to interpret every Hungarian phrase into English and every English phrase into Hungarian, with no answers, commentary, or backchannels.
- **There is no audio playback.** GPT-Live generates speech alongside its output captions; the app discards every `session.output_audio.delta`. It does not ask the model to remain silent, because that would suppress the translation captions too.
- The configuration sets `store: false` and has no Responses model, tools, or delegation backend. Audio is still processed by OpenAI and subject to the API account's data controls. This is not an offline app.
- GPT-Live sessions are billed by duration, including silence. Discarding generated audio does not make the session free or text-only on the server. See [current API pricing](https://developers.openai.com/api/docs/pricing#live-session-duration).
- Stop closes the microphone immediately, sends `session.close`, and waits up to eight seconds for `session.closed`. Missing final confirmation is surfaced. Transient connection failures are retried up to three times; the screen explicitly indicates the gap. Audio is not replayed after reconnecting. Expired sessions are renewed.

## Web development

The `web/` project uses the Cloudflare CLI, Vite and Durable Objects. Use Node 24.22+ (or another version accepted by `web/package.json`).

```sh
cd web
npm ci
npm run typecheck
npm test
npm run build
npm run dev
```

The deployed Worker is **family-translator** in the **Cooperative Code** account. `web/cloudflare.config.ts` defines its class, rate limiter and observability. Deploy with `npm run deploy` after authenticating the Cloudflare CLI, or upload the validated build through the connected Cloudflare API. No OpenAI secret is configured on the Worker.

## Build and check

The Xcode project is included. Regenerate it only after changing `project.yml`:

```sh
xcodegen generate
swift test
xcodebuild -project FamilyTranslator.xcodeproj \
  -scheme FamilyTranslator-macOS -configuration Debug \
  -derivedDataPath build/mac \
  -IDEBuildLocationStyle=Unique -allowProvisioningUpdates \
  CODE_SIGN_IDENTITY='Apple Development' build
xcodebuild -project FamilyTranslator.xcodeproj \
  -scheme FamilyTranslator-iOS -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/ios \
  -IDEBuildLocationStyle=Unique \
  CODE_SIGN_IDENTITY=- build
```

The 25 core tests cover wire configuration, PCM conversion, background-thread microphone callbacks and backpressure, independent microphone sessions and caption clocks, overlapping caption streams, late/duplicate events, bounded history, API-error redaction, and graceful/failed shutdown. The room tests exercise encrypted connections with concurrent audio, late-join snapshots, shared clearing, leaving, rejection of incorrect codes, strict invitation URL validation and decoding of a generated QR image, TV audio forwarding and translation-provider authorization. The OpenAI responses in tests are fixtures; they do not prove live translation quality or actual API access.

Simulator builds should retain ad-hoc signing so Keychain access works. An unsigned build can compile successfully but report Keychain error `-34018` at runtime. Physical devices use your Apple development team instead.

To preview the UI without a key, microphone, API traffic, or billing, launch a **Debug** build with `--demo`. For the labelled QR/web fixture room use `--demo-room`; it connects to Cloudflare but never captures audio or calls OpenAI. The preview is visibly labelled and unavailable in Release builds.

Structure:

- `App/`: iOS/macOS SwiftUI screens, microphone capture, Keychain, lifecycle and session orchestration.
- `AppTV/`: native read-only tvOS viewer and television artwork.
- `web/`: browser guest interface, PCM AudioWorklet and Cloudflare room relay.
- `Sources/TranslatorCore/`: Live wire protocol, WebSocket connection, audio conversion, caption assembly and encrypted nearby rooms.
- `Tests/TranslatorCoreTests/`: deterministic core tests.
- `scripts/generate-icon.swift` and `scripts/generate-tv-assets.swift`: local vector app-icon and TV artwork sources.

Before relying on this for a family visit, run one short real conversation in each direction on the actual device. No live OpenAI test can be completed without a suitable API key.
