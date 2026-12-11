//
//  main.swift
//  openclicky-browser-bridge
//
//  The native-messaging host OpenClicky's browser extension connects to
//  (`com.openclicky.browser_bridge`). The browser starts it with the port on
//  stdin and stdout; it relays each whole frame to OpenClicky's broker socket
//  and back, connecting only to the app it is bundled in, and ends when the
//  browser closes the port. Everything it does lives in OpenClickyCore
//  (`BrowserBridgeRelay`), so it is built and tested with the package. It
//  ships in OpenClicky.app/Contents/MacOS, signed with the hardened runtime
//  and no entitlements: it reads nothing of the user's.
//

import Darwin
import OpenClickyCore

// OpenClicky quitting mid-write must end the write with EPIPE, not kill the
// bridge with SIGPIPE, so it can wait for OpenClicky to come back.
signal(SIGPIPE, SIG_IGN)
exit(await BrowserBridgeRelay.run())
