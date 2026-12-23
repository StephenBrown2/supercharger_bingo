import SwiftUI
import WidgetKit

@main
struct NearestSiteActivityBundle: WidgetBundle {
  var body: some Widget { NearestSiteActivityWidget() }
}

/// The iOS side of the Android Live Update, laid out like it: the site and
/// the line under its name, the large distance on the right, then Navigate
/// and Check In.
struct NearestSiteActivityWidget: Widget {
  typealias Context = ActivityViewContext<NearestSiteAttributes>

  var body: some WidgetConfiguration {
    ActivityConfiguration(for: NearestSiteAttributes.self) { context in
      VStack(spacing: 10) {
        HStack(spacing: 10) {
          Bolt(size: 36)
          siteText(context)
          Spacer(minLength: 8)
          metric(context)
        }
        actions(context)
      }
      .padding()
      .widgetURL(context.state.link("site"))
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) { Bolt(size: 36) }
        DynamicIslandExpandedRegion(.center) { siteText(context) }
        DynamicIslandExpandedRegion(.trailing) { metric(context) }
        DynamicIslandExpandedRegion(.bottom) { actions(context) }
      } compactLeading: {
        Bolt(size: 22)
      } compactTrailing: {
        Text(context.isStale ? "" : context.state.chip ?? "")
      } minimal: {
        Bolt(size: 22)
      }
      .widgetURL(context.state.link("site"))
    }
  }

  private func siteText(_ context: Context) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(context.state.title).font(.headline)
      Text(
        context.isStale
          ? "Open the app to update" : context.state.metricLabel ?? context.state.body
      )
      .font(.subheadline)
      .foregroundStyle(.secondary)
    }
    .lineLimit(1)
  }

  /// Hidden once stale: a wrong distance is worse than none.
  @ViewBuilder private func metric(_ context: Context) -> some View {
    if let metric = context.state.metric, !context.isStale {
      Text(metric)
        .font(.title)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .layoutPriority(1)
    }
  }

  /// Links, not intent buttons: both actions open the app.
  private func actions(_ context: Context) -> some View {
    HStack(spacing: 8) {
      if let url = context.state.link("navigate") { action("Navigate", url) }
      if context.state.checkIn == true, !context.isStale,
        let url = context.state.link("checkin")
      {
        action("Check In", url)
      }
    }
  }

  private func action(_ title: String, _ url: URL) -> some View {
    Link(destination: url) {
      Text(title)
        .font(.headline)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.25), in: Capsule())
    }
  }
}

/// The app icon's white bolt on red.
private struct Bolt: View {
  let size: CGFloat

  var body: some View {
    Image(systemName: "bolt.fill")
      .font(.system(size: size * 0.55))
      .foregroundColor(.white)
      .frame(width: size, height: size)
      .background(Color(red: 232 / 255, green: 33 / 255, blue: 39 / 255), in: Circle())
      .accessibilityLabel("Nearest unvisited site")
  }
}
