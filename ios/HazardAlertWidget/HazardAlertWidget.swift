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

private let alertRed = Color(red: 0.73, green: 0.11, blue: 0.11)
private let questionSlate = Color(red: 0.12, green: 0.16, blue: 0.23)

struct HazardLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: HazardActivityAttributes.self) { context in
      LockScreenView(attributes: context.attributes, state: context.state)
        .activityBackgroundTint(context.state.isQuestion ? questionSlate : alertRed)
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      let state = context.state
      let attrs = context.attributes
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HazardIcon(symbol: attrs.symbolName, size: 44)
        }
        DynamicIslandExpandedRegion(.trailing) {
          if !state.isQuestion {
            Text(state.distanceText)
              .font(.title2.weight(.heavy))
              .foregroundStyle(.white)
              .minimumScaleFactor(0.6)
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
            AnswerButtons(reportId: attrs.reportId)
          } else {
            VStack(alignment: .leading, spacing: 6) {
              Text(state.detail).font(.subheadline).foregroundStyle(.white.opacity(0.85))
              ProgressView(value: state.progress).tint(.red)
            }
          }
        }
      } compactLeading: {
        Image(systemName: attrs.symbolName).foregroundStyle(.red)
      } compactTrailing: {
        Text(state.isQuestion ? "Still there?" : state.distanceText)
          .font(.caption.weight(.bold))
          .foregroundStyle(.red)
      } minimal: {
        Image(systemName: attrs.symbolName).foregroundStyle(.red)
      }
      .keylineTint(.red)
    }
  }
}

private struct HazardIcon: View {
  let symbol: String
  let size: CGFloat

  var body: some View {
    ZStack {
      Circle().fill(.white)
      Image(systemName: symbol)
        .font(.system(size: size * 0.48, weight: .bold))
        .foregroundStyle(alertRed)
    }
    .frame(width: size, height: size)
  }
}

private struct LockScreenView: View {
  let attributes: HazardActivityAttributes
  let state: HazardActivityAttributes.ContentState

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 12) {
        HazardIcon(symbol: attributes.symbolName, size: 48)
        VStack(alignment: .leading, spacing: 2) {
          Text(state.title)
            .font(.headline.weight(.heavy))
            .lineLimit(2)
          Text(state.detail)
            .font(.subheadline)
            .opacity(0.85)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        if !state.isQuestion {
          Text(state.distanceText)
            .font(.title.weight(.heavy))
            .minimumScaleFactor(0.6)
        }
      }
      if state.isQuestion {
        AnswerButtons(reportId: attributes.reportId)
      } else {
        ProgressView(value: state.progress).tint(.white)
      }
    }
    .foregroundStyle(.white)
    .padding(16)
  }
}

/// Yes / no buttons. Interactive Live Activities need iOS 17; on iOS 16 the
/// driver answers by voice (the app asks out loud).
private struct AnswerButtons: View {
  let reportId: String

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
      .tint(.white)
      .foregroundStyle(questionSlate)
      .font(.subheadline.weight(.bold))
    } else {
      Text("Say “yes” or “no”")
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.85))
    }
  }
}
