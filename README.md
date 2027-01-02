# RoadResolve

RoadResolve is a Flutter iOS app for reporting road hazards by voice while driving. It covers animal carcasses, fallen trees, and snow or ice, plus potholes, debris and "other". Reports are saved as **drafts** while you drive, and you can only **submit** them once the app detects you've stopped.

> Competition prototype. Triage, jurisdiction routing and crew recommendations are deterministic simulations, and reports stay on the device.

## What it does

| Flow | How |
|---|---|
| **Voice report** | You tap the mic and answer three short questions out loud: *What did you see? Is it blocking the road? Anything else?* You can say it all at once, e.g. "dead deer in the right lane", and the app skips the questions it already has answers to. |
| **Siri Shortcut** | "Hey Siri, report a fallen tree in RoadResolve". If you don't name the hazard, Siri asks for it. The app then opens, records GPS straight away, saves a draft, and offers optional follow-up questions. |
| **Dashcam** | Tap **Dashcam · 1 min** on the home screen, or say "Hey Siri, start dashcam in RoadResolve". The camera opens and records one minute hands-free, with no audio. An on-device model (MobileCLIP2-S0 + a hazard head trained on 7,547 open images from Hugging Face, Kaggle and iNaturalist, see [`ml/`](ml/README.md)) then finds the frames that best show a dead animal, fallen tree, snow, pothole or debris. Once you're parked, you tap the frames you want to send. The draft is pinned to where the best frame was shot. |
| **Driving mode** | When the app detects driving, the home screen switches to a dark, minimal layout. It has one large "Tap & speak" button and one-tap draft buttons for the three main hazards. |
| **Submit gate** | Submitting, editing and adding photos are locked while you drive. They unlock once the car has been still for 45 s, or straight away when you start walking, so a red light doesn't unlock them. |
| **Smart triage** | The app gives each report a priority score from 0 to 100 and explains every point. It also picks the jurisdiction (State DOT, County or Town, based on the road name), a recommended crew, equipment and a response target, and flags likely duplicates within 200 m. |
| **Hazard-ahead alerts** | When another driver has reported a hazard on your route, the app says, for example, "Caution. Dead deer reported 800 feet ahead, partly blocking a lane." It all lives in the **Dynamic Island** and on the Lock Screen, not inside the app. A single Live Activity runs for the whole drive:

- **Watching:** a road icon with ✓ (green) or the number of reports within 5 miles (amber). Expand it to see the nearest one.
- **Hazard ahead:** it turns red, makes a sound and briefly expands, then counts down the distance ("Dead deer ahead · 800 ft").
- **Just passed:** it asks "Was it still there?" with Still there / Gone buttons.

It returns to watching afterwards. iOS only lets an app start a Live Activity while it is open, so open RoadResolve once before you drive (or use the Siri shortcut); after that, alerts reach you with the phone locked or Maps in front. iOS hides an app's own activity from the Dynamic Island while that app is on screen, so switch to another app or lock the phone to see it. An alert fires only for hazards **ahead**: within about 45 s at your current speed (400 m to 2 km) and within ±35° of your heading. Each hazard is announced once per 30 min, and reports expire by type (deer 24 h, tree 48 h, snow 12 h). |
| **Crowd confirmation** | After you pass a hazard, the app asks "Was the fallen tree still there?" You answer yes or no by voice, or with the **Yes / Gone** buttons on the Live Activity (iOS 17+), without unlocking the phone. A "yes" keeps the report alive; two "gone" answers resolve it. |
| **Dashboard** | Community map (OpenStreetMap), My Reports (Drafts / Submitted), a status timeline, and a "Simulate agency update" button that steps a report through Submitted → Under review → Acknowledged → Crew on the way → Resolved for demos. |

Hero demo: a dead deer partly in a lane on NY-50 scores **High** priority, is routed to **State DOT**, and gets a **carcass-removal crew with traffic cones and an arrow board**.

## Architecture

```
lib/
  models/           HazardType, Blockage, Report, ReportStatus
  services/
    voice_parser.dart        speech → hazard / blockage (on-device keyword NLP)
    voice_service.dart       speech_to_text + flutter_tts (Bluetooth/CarPlay audio)
    voice_report_flow.dart   the hands-free conversation state machine
    driving_detector.dart    pure GPS + CoreMotion fusion with hysteresis (unit-tested)
    driving_monitor.dart     live sensors → DrivingState, demo override
    triage_engine.dart       priority score, jurisdiction, crew, duplicates
    siri_bridge.dart         receives Siri requests from native code
    road_video_service.dart  road clip → scored frames → best picks on the report
    hazard_alert_engine.dart which reports are ahead / passed / expired (pure, unit-tested)
    hazard_alert_service.dart GPS fixes → spoken alerts, "still there?" prompt, demo drive
    hazard_feed.dart         data source interface; LocalHazardFeed now, Supabase later
    report_store.dart        local-first persistence (shared_preferences)
  screens/          home (stopped + driving mode), voice report, map, my reports, detail, settings
ios/Runner/
  HazardIntents.swift      App Intents + AppShortcutsProvider (Siri phrases)
  ClearRoadsNative.swift   CoreMotion activity stream + Siri request queue + Live Activity controller → Flutter channels
  RoadVideoAnalyzer.swift  samples the clip at 2 fps, runs Core ML, sharpness, exports JPEGs (`clear_roads/frames`)
  HazardFrameScorer.mlpackage  on-device hazard model (23 MB), built by ml/export_coreml.py
ios/Shared/                compiled into both the app and the widget extension
  HazardActivityAttributes.swift   Live Activity data model
  HazardAnswerIntent.swift         Yes / Gone button intent (iOS 17)
ios/HazardAlertWidget/
  HazardAlertWidget.swift  Lock Screen + Dynamic Island UI for the hazard alert
ml/                        dataset download, training, Core ML export, reference frame picker
```

Hazard alerts live outside the app: Flutter drives an ActivityKit Live Activity through the `clear_roads/live_activity` channel. If Live Activities are off, the app posts a time-sensitive notification instead.

How Siri reaches Flutter: the App Intent runs `perform()` in the app process and adds the request to a queue in `UserDefaults`. Flutter empties that queue on launch and on resume, and native code also notifies Flutter when a request arrives while the app is already running. This works on a cold launch too.

## Running

Requires Xcode 15+, iOS 16.2+ (Live Activities; the Yes/Gone buttons need iOS 17) and Flutter 3.38+. Make sure Settings → RoadResolve → Live Activities is on.

```bash
flutter pub get
open ios/Runner.xcworkspace   # set your Signing Team on the Runner target
flutter run                    # on a real iPhone
```

- Siri phrases register automatically when the app is installed; you don't need to set anything up. You can also find them in the Shortcuts app under **RoadResolve**.
- Motion activity and Siri need a **physical device**. On the simulator the app falls back to GPS speed only, and you can simulate a drive with *Features → Location → Freeway Drive*.
- To show hazard alerts without a car, go to **Settings → Hazard-ahead alerts → Demo drive**. It simulates a 40-second drive north past the sample fallen tree and dead deer.
- For demos without a car, go to **Settings → Driving detection → Demo override** and choose *Driving* or *Stopped*.

```bash
flutter analyze
flutter test      # parser, triage rules, driving-detector hysteresis, JSON
```

## Phase 2 (out of scope for the prototype)

Shared backend so alerts come from *other* drivers' reports (Supabase + PostGIS implementing `HazardFeed`; today alerts use the reports stored on the device), background alerts via region monitoring, a multi-user dashboard, a real-time dashcam detector, photo-based AI classification, real road-ownership data, DOT and work-order integrations, a CarPlay app, Android Auto, push status updates.
