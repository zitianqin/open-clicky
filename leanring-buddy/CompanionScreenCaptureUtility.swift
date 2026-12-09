//
//  CompanionScreenCaptureUtility.swift
//  leanring-buddy
//
//  Standalone screenshot capture for the companion voice flow.
//  Decoupled from the legacy ScreenshotManager so the companion mode
//  can capture screenshots independently without session state.
//

import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct CompanionScreenCapture {
    let imageData: Data
    let label: String
    let isCursorScreen: Bool
    let displayWidthInPoints: Int
    let displayHeightInPoints: Int
    let displayFrame: CGRect
    let screenshotWidthInPixels: Int
    let screenshotHeightInPixels: Int

    /// Converts a point in the screenshot's pixel space (top-left origin, e.g.
    /// 1280x831, as Claude returns it) to an AppKit global screen point
    /// (bottom-left origin, in display points, e.g. on a 1512x982 display).
    func globalAppKitLocation(forScreenshotPixel screenshotPixelCoordinate: CGPoint) -> CGPoint {
        let screenshotWidth = CGFloat(screenshotWidthInPixels)
        let screenshotHeight = CGFloat(screenshotHeightInPixels)
        let displayWidth = CGFloat(displayWidthInPoints)
        let displayHeight = CGFloat(displayHeightInPoints)

        // Clamp to screenshot coordinate space
        let clampedX = max(0, min(screenshotPixelCoordinate.x, screenshotWidth))
        let clampedY = max(0, min(screenshotPixelCoordinate.y, screenshotHeight))

        // Scale from screenshot pixels to display points
        let displayLocalX = clampedX * (displayWidth / screenshotWidth)
        let displayLocalY = clampedY * (displayHeight / screenshotHeight)

        // Convert from top-left origin (screenshot) to bottom-left origin (AppKit)
        let appKitY = displayHeight - displayLocalY

        // Convert display-local coords to global screen coords
        return CGPoint(
            x: displayLocalX + displayFrame.origin.x,
            y: appKitY + displayFrame.origin.y
        )
    }
}

@MainActor
enum CompanionScreenCaptureUtility {

    /// Captures all connected displays as JPEG data, labeling each with
    /// whether the user's cursor is on that screen. This gives the AI
    /// full context across multiple monitors.
    static func captureAllScreensAsJPEG() async throws -> [CompanionScreenCapture] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

        guard !content.displays.isEmpty else {
            throw NSError(domain: "CompanionScreenCapture", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for capture"])
        }

        let mouseLocation = NSEvent.mouseLocation

        // Exclude all windows belonging to this app so the AI sees
        // only the user's content, not our overlays or panels.
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownAppWindows = content.windows.filter { window in
            window.owningApplication?.bundleIdentifier == ownBundleIdentifier
        }

        // Build a lookup from display ID to NSScreen so we can use AppKit-coordinate
        // frames instead of CG-coordinate frames. NSEvent.mouseLocation and NSScreen.frame
        // both use AppKit coordinates (bottom-left origin), while SCDisplay.frame uses
        // Core Graphics coordinates (top-left origin). On multi-display setups, the Y
        // origins differ for secondary displays, which breaks cursor-contains checks
        // and downstream coordinate conversions.
        var nsScreenByDisplayID: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            nsScreenByDisplayID[screen.displayID] = screen
        }

        // Sort displays so the cursor screen is always first
        let sortedDisplays = content.displays.sorted { displayA, displayB in
            let frameA = nsScreenByDisplayID[displayA.displayID]?.frame ?? displayA.frame
            let frameB = nsScreenByDisplayID[displayB.displayID]?.frame ?? displayB.frame
            let aContainsCursor = frameA.contains(mouseLocation)
            let bContainsCursor = frameB.contains(mouseLocation)
            if aContainsCursor != bContainsCursor { return aContainsCursor }
            return false
        }

        // Build each display's capture request on the main actor (NSScreen and
        // NSEvent are main-thread APIs), then capture and encode all displays
        // in parallel off the main thread.
        struct DisplayCaptureRequest {
            let filter: SCContentFilter
            let configuration: SCStreamConfiguration
            let label: String
            let isCursorScreen: Bool
            let displayFrame: CGRect
        }

        var captureRequests: [DisplayCaptureRequest] = []

        for (displayIndex, display) in sortedDisplays.enumerated() {
            // Use NSScreen.frame (AppKit coordinates, bottom-left origin) so
            // displayFrame is in the same coordinate system as NSEvent.mouseLocation
            // and the overlay window's screenFrame in BlueCursorView.
            let displayFrame = nsScreenByDisplayID[display.displayID]?.frame
                ?? CGRect(x: display.frame.origin.x, y: display.frame.origin.y,
                          width: CGFloat(display.width), height: CGFloat(display.height))
            let isCursorScreen = displayFrame.contains(mouseLocation)

            let filter = SCContentFilter(display: display, excludingWindows: ownAppWindows)

            let configuration = SCStreamConfiguration()
            let maxDimension = 1280
            let aspectRatio = CGFloat(display.width) / CGFloat(display.height)
            if display.width >= display.height {
                configuration.width = maxDimension
                configuration.height = Int(CGFloat(maxDimension) / aspectRatio)
            } else {
                configuration.height = maxDimension
                configuration.width = Int(CGFloat(maxDimension) * aspectRatio)
            }

            let screenLabel: String
            if sortedDisplays.count == 1 {
                screenLabel = "user's screen (cursor is here)"
            } else if isCursorScreen {
                screenLabel = "screen \(displayIndex + 1) of \(sortedDisplays.count) — cursor is on this screen (primary focus)"
            } else {
                screenLabel = "screen \(displayIndex + 1) of \(sortedDisplays.count) — secondary screen"
            }

            captureRequests.append(DisplayCaptureRequest(
                filter: filter,
                configuration: configuration,
                label: screenLabel,
                isCursorScreen: isCursorScreen,
                displayFrame: displayFrame
            ))
        }

        let jpegDataByRequestIndex = try await withThrowingTaskGroup(of: (Int, Data?).self) { group in
            for (requestIndex, captureRequest) in captureRequests.enumerated() {
                let filter = captureRequest.filter
                let configuration = captureRequest.configuration
                group.addTask {
                    let jpegData = try await captureDisplayAsJPEG(filter: filter, configuration: configuration)
                    return (requestIndex, jpegData)
                }
            }

            var jpegDataByRequestIndex: [Int: Data] = [:]
            for try await (requestIndex, jpegData) in group {
                jpegDataByRequestIndex[requestIndex] = jpegData
            }
            return jpegDataByRequestIndex
        }

        // Keep the cursor-screen-first order; skip any display that failed to encode.
        var capturedScreens: [CompanionScreenCapture] = []
        for (requestIndex, captureRequest) in captureRequests.enumerated() {
            guard let jpegData = jpegDataByRequestIndex[requestIndex] else { continue }

            capturedScreens.append(CompanionScreenCapture(
                imageData: jpegData,
                label: captureRequest.label,
                isCursorScreen: captureRequest.isCursorScreen,
                displayWidthInPoints: Int(captureRequest.displayFrame.width),
                displayHeightInPoints: Int(captureRequest.displayFrame.height),
                displayFrame: captureRequest.displayFrame,
                screenshotWidthInPixels: captureRequest.configuration.width,
                screenshotHeightInPixels: captureRequest.configuration.height
            ))
        }

        guard !capturedScreens.isEmpty else {
            throw NSError(domain: "CompanionScreenCapture", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to capture any screen"])
        }

        return capturedScreens
    }

    /// Captures one display and encodes it as JPEG. Runs off the main actor so
    /// encoding a 1280px frame doesn't stall the overlay's cursor animation.
    /// Returns nil if encoding fails.
    @concurrent
    private nonisolated static func captureDisplayAsJPEG(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> Data? {
        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )

        let jpegData = NSMutableData()
        guard let imageDestination = CGImageDestinationCreateWithData(
            jpegData, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            return nil
        }

        let encodingOptions = [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        CGImageDestinationAddImage(imageDestination, cgImage, encodingOptions)
        guard CGImageDestinationFinalize(imageDestination) else { return nil }

        return jpegData as Data
    }
}
