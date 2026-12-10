//
//  TrackpadConfigurationView.swift
//  Loop
//
//  Settings for the title-bar, Dock and menu-bar trackpad gestures.
//

import Luminare
import SwiftUI
import TrackpadGestures

struct TrackpadConfigurationView: View {
    private typealias Key = TrackpadGesturesSettings.Key

    @AppStorage(Key.enabled) private var enabled = true
    @AppStorage(Key.sensitivity) private var sensitivity = 45.0
    @AppStorage(Key.haptics) private var haptics = true
    @AppStorage(Key.grid) private var grid = "halves"
    @AppStorage(Key.upFillsAlmost) private var upFillsAlmost = false
    @AppStorage(Key.matchSystemMargins) private var matchSystemMargins = true
    @AppStorage(Key.gap) private var gap = 0.0
    @AppStorage(Key.activateAfterSnap) private var activateAfterSnap = false
    @AppStorage(Key.dragToUnsnap) private var dragToUnsnap = true
    @AppStorage(Key.pinchGestures) private var pinchGestures = true
    @AppStorage(Key.doubleTapGesture) private var doubleTapGesture = true
    @AppStorage(Key.dockGestures) private var dockGestures = true
    @AppStorage(Key.menubarGestures) private var menubarGestures = true
    @AppStorage(Key.spaceGestures) private var spaceGestures = true
    @AppStorage(Key.showPreview) private var showPreview = true
    @AppStorage(Key.showTooltip) private var showTooltip = true
    @AppStorage(Key.tooltipSize) private var tooltipSize = 5.0
    @AppStorage(Key.hideCursor) private var hideCursor = true
    @AppStorage(Key.titlebarHeight) private var titlebarHeight = 40.0
    @AppStorage(Key.chainTimeout) private var chainTimeout = 1.0
    @AppStorage(Key.excludedApps) private var excludedApps = TrackpadGesturesSettings.defaultExcluded

    private static let grids = ["halves", "thirds", "ninths"]

    var body: some View {
        LuminareForm {
            LuminareSection {
                LuminareToggle("Trackpad gestures", isOn: $enabled)
                LuminareSlider(
                    "Swipe distance",
                    value: $sensitivity,
                    in: 20...90,
                    format: .number.precision(.fractionLength(0...0)),
                    suffix: Text("pt")
                )
                LuminareToggle("Haptic feedback", isOn: $haptics)
            }

            LuminareSection("Snapping") {
                LuminarePickerMenu("Grid without modifier", selection: $grid, items: Self.grids) { item in
                    Text(Self.gridTitle(item))
                }
                LuminareToggle("Swipe up fills almost the whole screen", isOn: $upFillsAlmost)
                LuminareToggle("Match macOS tiling margins", isOn: $matchSystemMargins)
                if !matchSystemMargins {
                    LuminareSlider(
                        "Gap between windows",
                        value: $gap,
                        in: 0...40,
                        format: .number.precision(.fractionLength(0...0)),
                        suffix: Text("px", comment: "Unit symbol: pixels")
                    )
                }
                LuminareToggle("Activate window after snapping", isOn: $activateAfterSnap)
                LuminareToggle("Drag title bar to unsnap", isOn: $dragToUnsnap)
            }

            LuminareSection("Gestures") {
                LuminareToggle("Pinch to close or enter full screen", isOn: $pinchGestures)
                LuminareToggle("Double tap to unsnap or center", isOn: $doubleTapGesture)
                LuminareToggle("Move windows between spaces (⌥ or tap and hold)", isOn: $spaceGestures)
                LuminareToggle("Dock gestures", isOn: $dockGestures)
                LuminareToggle("Menu bar gestures", isOn: $menubarGestures)
            }

            LuminareSection("Feedback") {
                LuminareToggle("Live preview (full size)", isOn: $showPreview)
                LuminareToggle("Show tooltip at the pointer", isOn: $showTooltip)
                if showTooltip {
                    LuminareSlider(
                        "Tooltip size",
                        value: $tooltipSize,
                        in: 1...10,
                        sliderStep: 1,
                        format: .number.precision(.fractionLength(0...0))
                    )
                    LuminareToggle("Hide pointer while swiping", isOn: $hideCursor)
                }
            }

            LuminareSection("Advanced") {
                LuminareSlider(
                    "Title bar height",
                    value: $titlebarHeight,
                    in: 20...80,
                    format: .number.precision(.fractionLength(0...0)),
                    suffix: Text("pt")
                )
                LuminareSlider(
                    "Follow-up time",
                    value: $chainTimeout,
                    in: 0...3,
                    format: .number.precision(.fractionLength(1...1)),
                    suffix: Text("s")
                )
                LuminareTextField("Excluded bundle IDs, comma separated", text: excludedBinding)
            }

            LuminareSection("Gesture Guide") {
                ForEach(Self.guide, id: \.gesture) { row in
                    LuminareCompose {
                        Text(row.action)
                            .foregroundStyle(.secondary)
                    } label: {
                        Text(row.gesture)
                    }
                }
            }
        }
    }

    /// One line in the settings, newline-separated in storage.
    private var excludedBinding: Binding<String?> {
        Binding(
            get: { excludedApps.split(whereSeparator: \.isNewline).joined(separator: ", ") },
            set: { excludedApps = ($0 ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: "\n") }
        )
    }

    private static func gridTitle(_ grid: String) -> String {
        switch grid {
        case "thirds": "3 × 2"
        case "ninths": "3 × 3"
        default: "2 × 2"
        }
    }

    private static let guide: [(gesture: String, action: String)] = [
        ("Title bar: swipe ← / →", "Left / right half, again: next screen"),
        ("Title bar: sideways + up or down", "Quarter (both orders)"),
        ("Title bar: swipe ↑", "Fill the screen"),
        ("Title bar: swipe ↑ twice", "Top half"),
        ("Title bar: swipe ↓", "Minimize (after 0.3 s)"),
        ("Title bar: swipe ↓ twice", "Bottom half"),
        ("Twice = lift and swipe again within 0.3 s,", "or pause until the tick, then go on"),
        ("Title bar: ⇧ + swipe ← / →", "Thirds; twice: two thirds"),
        ("Title bar: ⇧ + sideways + up or down", "Sixths"),
        ("Title bar: ⇧⌥ + sideways + up or down", "Ninths; a second swipe on an axis: two or four ninths"),
        ("⇧ or ⇧⌥: hold, then swipe, or ← and →", "Middle column"),
        ("⇧⌥: ↑ and ↓ in one gesture", "Middle row"),
        ("Title bar: hold, then swipe ↓", "Bottom half"),
        ("Title bar: hold, then swipe ↑", "Enter or exit full screen"),
        ("Title bar: hold, then swipe ← / →", "Move to the next space"),
        ("Title bar: ⌥ + swipe ← / →", "Move to the next space"),
        ("Title bar: ⌥ + swipe ↑", "Enter or exit full screen"),
        ("Title bar: ⌥ + swipe ↓ / twice", "Close window / quit app"),
        ("Title bar: ⌘ (or ⌃) + swipe", "Move to the screen in that direction"),
        ("Title bar: pinch in / twice", "Close window / quit app"),
        ("Title bar: pinch out", "Enter or exit full screen"),
        ("Title bar: pinch out twice (2 screens)", "Full screen on the other screen"),
        ("Title bar: double tap / ⌥ double tap", "Unsnap or center / hide app"),
        ("Dock icon: swipe ↑ / ↓", "Restore / minimize a window (⇧: all)"),
        ("Dock icon: swipe ← / →", "Switch between the app's windows"),
        ("Dock icon: pinch in / twice", "Quit / minimize all windows"),
        ("Dock icon: pinch out / twice", "New window / restore all windows"),
        ("Dock icon: double tap", "Hide the app (⇧: other apps)"),
        ("Menu bar: swipe ↓ / ↑", "Minimize / restore all windows on that screen"),
        ("Menu bar: swipe twice or ⇧", "The same on all screens")
    ]
}
