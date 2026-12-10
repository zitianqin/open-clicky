//
//  JobsListSection.swift
//  OpenClicky
//
//  The menu-bar panel's Jobs section: the most recent background jobs (a
//  click shows the job's card), records that couldn't be read, why jobs are
//  off when they are, and the way to the jobs folder.
//

import OpenClickyCore
import SwiftUI

struct JobsListSection: View {
    @ObservedObject var jobsModel: JobsModel
    @ObservedObject var agentSetupManager: AgentSetupManager

    /// Enough to reach the jobs the card stack is hiding without the panel
    /// growing past a laptop screen. Counts only each routine's latest run.
    private static let maximumListedJobCount = 8

    var body: some View {
        if isShown {
            VStack(alignment: .leading, spacing: 2) {
                Text("JOBS")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 6)

                if let unavailableLine {
                    Text(unavailableLine)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 4)
                } else if agentSetupManager.selectedAgentKind != .claudeCode {
                    Text("Jobs run on Claude Code; switch agent to start new ones.")
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 4)
                }

                ForEach(RoutineRunHistory.keepingOnlyLatestRunPerRoutine(jobsModel.jobRecordsMostRecentFirst).prefix(Self.maximumListedJobCount), id: \.id) { jobRecord in
                    JobsListRow(
                        jobCardPresentation: JobCardPresentation(jobRecord: jobRecord),
                        showCard: { jobsModel.showCard(of: jobRecord.id) },
                        openFolder: { jobsModel.openFolder(of: jobRecord.id) }
                    )
                }

                ForEach(jobsModel.recordLoadFailures, id: \.recordFolderURL) { recordLoadFailure in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 11))
                            .foregroundColor(DS.Colors.warning)
                            .frame(width: 16)
                        Text("Couldn't read a job")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(DS.Colors.textSecondary)
                            .help(recordLoadFailure.detail)
                        Spacer()
                        PanelLinkButton(title: "Show in Finder", color: DS.Colors.textTertiary) {
                            jobsModel.revealRecordFolder(of: recordLoadFailure)
                        }
                        .accessibilityLabel("Show the unreadable job in Finder")
                    }
                    .padding(.vertical, 4)
                }

                if !jobsModel.jobRecordsByJobID.isEmpty {
                    PanelLinkButton(title: "Open jobs folder", color: DS.Colors.textTertiary) {
                        jobsModel.openAgentFolder()
                    }
                    .padding(.top, 4)
                }
            }
            // Inside the condition, so a hidden section leaves no gap.
            .padding(.top, 16)
            .padding(.horizontal, 16)
        }
    }

    /// Shown once there is something to show: jobs, unreadable records, or
    /// a reason jobs are off. Before launch recovery and while quitting
    /// there's nothing to say.
    private var isShown: Bool {
        !jobsModel.jobRecordsByJobID.isEmpty || !jobsModel.recordLoadFailures.isEmpty || unavailableLine != nil
    }

    /// Why jobs are off (another OpenClicky holds them, or the jobs folder
    /// can't be read), or nil when they're on or there's nothing to explain.
    private var unavailableLine: String? {
        switch jobsModel.availability {
        case .available, .unavailable(.notStartedYet), .unavailable(.quitting):
            return nil
        case .unavailable(.jobsFolderInUseByAnotherOpenClicky):
            // One sentence and no path: the center logs the folder (privately).
            return "Jobs are off while another copy of OpenClicky is open."
        case .unavailable(let unavailableReason):
            return "Jobs are off. \(unavailableReason.description)."
        }
    }
}

/// One job: its title (a click shows its card: brought back if dismissed,
/// the stack expanded if it's past the first cards), state and when it last
/// changed, and Open folder.
private struct JobsListRow: View {
    let jobCardPresentation: JobCardPresentation
    let showCard: () -> Void
    let openFolder: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: showCard) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(jobCardPresentation.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(isHovering ? DS.Colors.textPrimary : DS.Colors.textSecondary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(jobCardPresentation.stateLine)
                            .lineLimit(1)
                        Text("·")
                        Text(jobCardPresentation.lifecycleStateChangedAt, style: .relative)
                            .lineLimit(1)
                    }
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .pointerCursor()
            .accessibilityLabel("\(jobCardPresentation.title), \(jobCardPresentation.stateLine)")
            .accessibilityHint("Shows its card on screen")

            JobsListIconButton(systemImageName: "folder", accessibilityLabel: "Open the folder of \(jobCardPresentation.title)", action: openFolder)
        }
        .padding(.vertical, 4)
    }
}

/// A small icon button in a list row that brightens under the pointer.
private struct JobsListIconButton: View {
    let systemImageName: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImageName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isHovering ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .help(accessibilityLabel)
        .accessibilityLabel(accessibilityLabel)
    }
}
