//
//  main.swift
//  openclicky-mac-tools
//
//  The built-in "Mac apps" connector: an MCP server on stdin and stdout that a
//  background job's Claude Code starts (see `MacAppsConnector`). It ships in
//  OpenClicky.app/Contents/MacOS, where the app finds it with
//  `Bundle.main.url(forAuxiliaryExecutable:)`. Everything it does lives in
//  OpenClickyCore (`MacAppsHelper`), so it is built and tested with the package.
//
//  macOS attributes its Calendar, Reminders and Contacts reads to OpenClicky,
//  the app that started the job's CLI (spike R1), so it uses OpenClicky's
//  grants and never asks for one itself.
//

import Darwin
import OpenClickyCore

// A CLI that goes away mid-answer must end the write with EPIPE, which the
// transport reports, rather than killing the helper with SIGPIPE.
signal(SIGPIPE, SIG_IGN)
exit(await MacAppsHelper.run(commandLineArguments: Array(CommandLine.arguments.dropFirst())))
