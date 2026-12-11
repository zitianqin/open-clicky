//
//  main.swift
//  OpenClicky Updater
//
//  The app that runs Sparkle for OpenClicky. It ships in
//  OpenClicky.app/Contents/Helpers and updates the app it's in. OpenClicky
//  starts it through LaunchServices, so it is its own responsible process and
//  holds none of OpenClicky's privacy grants. That is why Sparkle lives here
//  and not in OpenClicky: without a Developer ID (no team), Sparkle.framework
//  only loads with library validation off, and a process with library
//  validation off can be made to load a swapped-in framework. That process
//  must never be the one holding Screen Recording and Accessibility.
//

import AppKit

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let updaterAppDelegate = UpdaterAppDelegate()
    application.delegate = updaterAppDelegate
    application.run()
}
