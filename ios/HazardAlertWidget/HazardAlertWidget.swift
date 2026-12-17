import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HazardAlertWidgetBundle: WidgetBundle {
  var body: some Widget {
    HazardLiveActivity()
  }
}

private let alertRed = Color(red: 0.86, green: 0.15, blue: 0.15)
private let watchGreen = Color(red: 0.20, green: 0.78, blue: 0.45)
private let watchAmber = Color(red: 0.98, green: 0.70, blue: 0.15)
private let questionBlue = Color(red: 0.35, green: 0.62, blue: 1.0)

private let lockRed = Color(red: 0.73, green: 0.11, blue: 0.11)
private let lockSlate = Color(red: 0.12, green: 0.16, blue: 0.23)

private extension HazardActivityAttributes.ContentState {
  /// Accent used in the Dynamic Island (always on a black background).
  var accent: Color {
    if isAlert { return alertRed }
    if isQuestion { return questionBlue }
    return hasNearby ? watchAmber : watchGreen
  }

  /// Lock Screen background.
  var lockTint: Color { isAlert ? lockRed : lockSlate }
}

struct HazardLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: HazardActivityAttributes.self) { context in
      LockScreenView(state: context.state, isStale: context.isStale)
        .activityBackgroundTint(context.state.lockTint)
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      let state = context.state
      return DynamicIsland {
        // Expanded: long-press the island, or shown automatically for a
        // moment when a hazard alert or the question arrives.
        DynamicIslandExpandedRegion(.leading) {
          HazardIcon(state: state, size: 44)
            .padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.trailing) {
          if !state.isQuestion {
            Text(state.distanceText)
              .font(.title2.weight(.heavy))
              .foregroundStyle(state.accent)
              .minimumScaleFactor(0.5)
              .lineLimit(1)
              .padding(.trailing, 4)
          }
        }
        DynamicIslandExpandedRegion(.center) {
          Text(state.title)
            .font(.headline.weight(.bold))
            .lineLimit(2)
            .foregroundStyle(.white)
        }
        DynamicIslandExpandedRegion(.bottom) {
          if state.isQuestion {
            AnswerButtons(reportId: state.reportId, tint: questionBlue)
          } else {
            VStack(alignment: .leading, spacing: 6) {
              Text(context.isStale && state.isWatching ? "Paused · open Clear Roads" : state.detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
              if state.isAlert {
                ProgressView(value: state.progress).tint(alertRed)
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      } compactLeading: {
        Image(systemName: state.symbolName)
          .foregroundStyle(state.accent)
      } compactTrailing: {
        Text(compactText(state))
          .font(.caption.weight(.bold))
          .foregroundStyle(state.accent)
          .lineLimit(1)
          .minimumScaleFactor(0.7)
      } minimal: {
        // Shown when another app's activity shares the island.
        Image(systemName: state.symbolName)
          .foregroundStyle(state.accent)
      }
      .keylineTint(state.accent)
    }
  }

  private func compactText(_ s: HazardActivityAttributes.ContentState) -> String {
    if s.isQuestion { return "Still there?" }
    if s.isWatching {
      // "2 nearby" is too wide for the compact slot.
      return s.hasNearby ? s.distanceText.replacingOccurrences(of: " nearby", with: "") : "✓"
    }
    return s.distanceText
  }
}

private struct HazardIcon: View {
  let state: HazardActivityAttributes.ContentState
  let size: CGFloat

  var body: some View {
    ZStack {
      Circle().fill(state.accent)
      Image(systemName: state.symbolName)
        .font(.system(size: size * 0.46, weight: .bold))
        .foregroundStyle(.white)
    }
    .frame(width: size, height: size)
  }
}

private struct LockScreenView: View {
  let state: HazardActivityAttributes.ContentState
  let isStale: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 12) {
        HazardIcon(state: state, size: state.isWatching ? 36 : 48)
        VStack(alignment: .leading, spacing: 2) {
          Text(state.title)
            .font(state.isWatching ? .subheadline.weight(.bold) : .headline.weight(.heavy))
            .lineLimit(2)
          Text(isStale && state.isWatching ? "Paused · open Clear Roads" : state.detail)
            .font(.subheadline)
            .opacity(0.85)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        if !state.isQuestion {
          Text(state.distanceText)
            .font(state.isWatching ? .headline.weight(.bold) : .title.weight(.heavy))
            .foregroundStyle(state.isWatching ? state.accent : .white)
            .minimumScaleFactor(0.6)
        }
      }
      if state.isQuestion {
        AnswerButtons(reportId: state.reportId, tint: .white)
      } else if state.isAlert {
        ProgressView(value: state.progress).tint(.white)
      }
    }
    .foregroundStyle(.white)
    .padding(state.isWatching ? 12 : 16)
  }
}

/// Yes / no buttons. Interactive Live Activities need iOS 17; on iOS 16 the
/// driver answers by voice (the app asks out loud).
private struct AnswerButtons: View {
  let reportId: String
  let tint: Color

  var body: some View {
    if #available(iOS 17.0, *) {
      HStack(spacing: 10) {
        Button(intent: AnswerStillThereIntent(reportId: reportId, stillThere: true)) {
          Label("Still there", systemImage: "checkmark")
            .frame(maxWidth: .infinity)
        }
        Button(intent: AnswerStillThereIntent(reportId: reportId, stillThere: false)) {
          Label("Gone", systemImage: "xmark")
            .frame(maxWidth: .infinity)
        }
      }
      .buttonStyle(.borderedProminent)
      .tint(tint)
      .foregroundStyle(lockSlate)
      .font(.subheadline.weight(.bold))
    } else {
      Text("Say “yes” or “no”")
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.85))
    }
  }
}
