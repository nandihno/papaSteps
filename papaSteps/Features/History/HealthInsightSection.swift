import SwiftUI

struct HealthInsightSection: View {
    let detail: WalkDetail
    let accessState: HealthAccessState
    let isRefreshing: Bool
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Apple Health", systemImage: WalkSymbol.healthDetail)
                    .font(.headline)
                    .foregroundStyle(Color.signalHealth)
                    .accessibilityIdentifier("health.insights")
                Spacer()
                enrichmentStatus
            }

            WalkMetricGrid {
                WalkMetricCard(
                    title: "Average heart rate",
                    value: heartRateValue,
                    detail: heartRateDetail,
                    systemImage: WalkSymbol.health
                )
                .accessibilityIdentifier("health.heartRate")

                WalkMetricCard(
                    title: "Walking asymmetry",
                    value: asymmetryValue,
                    detail: asymmetryDetail,
                    systemImage: WalkSymbol.motion
                )
                .accessibilityIdentifier("health.asymmetry")
            }

            if let zones = detail.heartRateZones {
                heartRateZoneBreakdown(zones)
                    .accessibilityIdentifier("health.heartRateZones")
            }

            if accessState == .requested {
                Button {
                    refresh()
                } label: {
                    Label("Refresh Health Insights", systemImage: WalkSymbol.refresh)
                }
                .buttonStyle(.bordered)
                .disabled(isRefreshing)
                .accessibilityIdentifier("health.refresh")
            } else if accessState == .notRequested {
                Text("Connect Apple Health from the Walk screen settings to add optional post-walk insights.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if detail.healthWorkoutExportStatus != .disabled {
                Label(workoutStatusText, systemImage: detail.healthWorkoutExportStatus.symbolName)
                    .font(.footnote)
                    .foregroundStyle(detail.healthWorkoutExportStatus.signalColor)
            }
        }
        .padding(Spacing.cardPadding)
        .tintedSurface(.signalHealth)
    }

    /// Time the walk spent in each heart-rate zone.
    ///
    /// Bars are proportional to measured time rather than to the walk's
    /// duration, because zones only account for the stretches where the
    /// recording device actually had a reading.
    private func heartRateZoneBreakdown(
        _ zones: WalkHeartRateZones
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Time in zone")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(zoneSourceText(zones.source))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(zones.zones) { zone in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Zone \(zone.index)")
                            .font(.caption.weight(.medium))
                        Text(zoneRangeText(zone))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 78, alignment: .leading)

                    ProgressView(
                        value: zone.duration,
                        total: max(zones.coveredDuration, 1)
                    )
                    .tint(Color.signalHealth)

                    Text(WalkMetricFormatting.duration(zone.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(zone.duration > 0 ? .primary : .secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    "Zone \(zone.index), \(zoneRangeText(zone)), \(WalkMetricFormatting.duration(zone.duration))"
                )
            }
        }
    }

    private func zoneRangeText(_ zone: WalkHeartRateZone) -> String {
        switch (zone.minimumBeatsPerMinute, zone.maximumBeatsPerMinute) {
        case let (minimum?, maximum?):
            "\(Int(minimum.rounded()))–\(Int(maximum.rounded())) bpm"
        case let (minimum?, nil):
            "\(Int(minimum.rounded()))+ bpm"
        case let (nil, maximum?):
            "Under \(Int(maximum.rounded())) bpm"
        case (nil, nil):
            "Full range"
        }
    }

    private func zoneSourceText(_ source: WalkHeartRateZoneSource) -> String {
        switch source {
        case .system: "Calculated by Health"
        case .user: "Your Health settings"
        case .app: "Set by the recording app"
        }
    }

    private var enrichmentStatus: some View {
        Text(enrichmentStatusText)
            .font(.caption.weight(.semibold))
            .foregroundStyle(
                isRefreshing ? Color.signalNeutral : detail.healthEnrichmentStatus.signalColor
            )
    }

    private var enrichmentStatusText: String {
        if isRefreshing {
            return HealthEnrichmentStatus.pending.displayName
        }
        return detail.healthEnrichmentStatus.displayName
    }

    private var heartRateValue: String {
        detail.averageHeartRate.map { "\(Int($0.rounded())) bpm" } ?? "Not available"
    }

    private var heartRateDetail: String {
        guard detail.averageHeartRate != nil else { return unavailableDetail }
        return coverageDetail(
            sampleCount: detail.heartRateSampleCount,
            coveredDuration: detail.heartRateCoveredDuration,
            sourceName: detail.heartRateSourceName
        )
    }

    private var asymmetryValue: String {
        guard let value = detail.walkingAsymmetryAverage else { return "Not available" }
        return value.formatted(.percent.precision(.fractionLength(1)))
    }

    private var asymmetryDetail: String {
        guard detail.walkingAsymmetryAverage != nil else { return unavailableDetail }
        return coverageDetail(
            sampleCount: detail.walkingAsymmetrySampleCount,
            coveredDuration: detail.walkingAsymmetryCoveredDuration,
            sourceName: detail.walkingAsymmetrySourceName
        )
    }

    private var unavailableDetail: String {
        switch detail.healthEnrichmentStatus {
        case .pending: "Checking Health…"
        case .completed: "No matching samples"
        case .failed: "Refresh to try again"
        case .unavailable: "Health unavailable"
        case .notRequested: "Optional insight"
        }
    }

    private func coverageDetail(
        sampleCount: Int,
        coveredDuration: TimeInterval?,
        sourceName: String?
    ) -> String {
        var parts = ["\(sampleCount) sample\(sampleCount == 1 ? "" : "s")"]
        if let coveredDuration, coveredDuration > 0 {
            parts.append("\(Int(coveredDuration / 60)) min coverage")
        }
        if let sourceName { parts.append(sourceName) }
        return parts.joined(separator: " · ")
    }

    private var workoutStatusText: String {
        if detail.healthWorkoutExportStatus == .failed,
           let error = detail.healthWorkoutExportError {
            return error
        }
        return detail.healthWorkoutExportStatus.displayName
    }
}
