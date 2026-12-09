//
//  PanelControls.swift
//  OpenClicky
//
//  The menu and text-link controls shared by the menu bar panel and the
//  settings window, so both draw and behave the same.
//

import SwiftUI

/// A menu showing its selected option, shared by the panel's agent and model
/// rows and the settings window's voice row. The up-down chevron marks it as
/// a menu (the borderless style's own indicator is hidden so every row draws
/// the same one), and the label brightens under the pointer so it reads as
/// clickable.
///
/// With `maximumWidth`, a longer label is cut short with "…" instead of
/// widening its row. The label is drawn by AppKit, which truncates at the end
/// whatever SwiftUI truncation mode is set (measured), so none is set.
struct PanelMenu<MenuContent: View>: View {
    let selectedOptionDisplayName: String
    var maximumWidth: CGFloat? = nil
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var isHovering = false

    var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 4) {
                Text(selectedOptionDisplayName)
                    .font(.system(size: 12, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundColor(isHovering ? DS.Colors.textPrimary : DS.Colors.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        // Capped before fixedSize, so a label shorter than the cap still
        // hugs its text (measured; without a cap this is plain fixedSize).
        .frame(maxWidth: maximumWidth)
        .fixedSize()
        .onHover { isHovering = $0 }
        .pointerCursor()
    }
}

/// A one-line text link in the panel or the settings window: pointer cursor, underlined on hover so
/// it reads as clickable.
struct PanelLinkButton: View {
    let title: String
    let color: Color
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(color)
                .underline(isHovering)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
    }
}
