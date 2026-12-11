import Foundation
import Testing
@testable import OpenClickyCore

// Native-messaging framing, the host manifest, the extension's id and where each browser
// looks for the manifest.
struct NativeMessagingTests {
    private func frame(_ text: String) throws -> Data {
        try NativeMessagingFrame.framed(Data(text.utf8))
    }

    @Test func aFrameIsTheNativeEndianLengthThenTheMessage() throws {
        let framedMessage = try frame("{}")
        #expect(framedMessage == withUnsafeBytes(of: UInt32(2)) { Data($0) } + Data("{}".utf8))
    }

    @Test func refusesToWriteAMessageOverOneMebibyte() throws {
        let largestMessage = Data(count: NativeMessagingFrame.maximumOutgoingMessageByteCount)
        #expect(try NativeMessagingFrame.framed(largestMessage).count == largestMessage.count + NativeMessagingFrame.lengthPrefixByteCount)
        #expect(throws: NativeMessagingFrameError.messageTooLong(byteCount: largestMessage.count + 1, maximumByteCount: NativeMessagingFrame.maximumOutgoingMessageByteCount)) {
            try NativeMessagingFrame.framed(largestMessage + Data([0]))
        }
    }

    // Three messages read in every split of their bytes into two reads come out the same.
    @Test func readsMessagesWhateverTheReadsSplitThemInto() throws {
        let messageTexts = [#"{"a":1}"#, "", #"{"b":"\#(String(repeating: "x", count: 300))"}"#]
        let streamBytes = try messageTexts.map(frame).reduce(Data(), +)
        for splitOffset in 0...streamBytes.count {
            var reader = NativeMessagingFrameReader()
            let firstMessages = try reader.messages(appending: streamBytes.prefix(splitOffset))
            let laterMessages = try reader.messages(appending: streamBytes.dropFirst(splitOffset))
            #expect((firstMessages + laterMessages).map { String(decoding: $0, as: UTF8.self) } == messageTexts)
        }
    }

    @Test func readsAMessageArrivingOneByteAtATime() throws {
        var reader = NativeMessagingFrameReader()
        var receivedMessages: [Data] = []
        for streamByte in try frame("hello") + frame("again") {
            receivedMessages += try reader.messages(appending: Data([streamByte]))
        }
        #expect(receivedMessages == [Data("hello".utf8), Data("again".utf8)])
    }

    // An oversize length is refused as soon as it is read, and nothing after it is trusted.
    @Test func refusesAnOversizeMessageFromItsLengthAlone() throws {
        var reader = NativeMessagingFrameReader(maximumIncomingMessageByteCount: 8)
        #expect(try reader.messages(appending: frame("12345678")) == [Data("12345678".utf8)])
        let oversizeLength = withUnsafeBytes(of: UInt32(9)) { Data($0) }
        #expect(throws: NativeMessagingFrameError.messageTooLong(byteCount: 9, maximumByteCount: 8)) {
            try reader.messages(appending: oversizeLength)
        }
        #expect(throws: NativeMessagingFrameError.self) { try reader.messages(appending: frame("ok")) }
        #expect(NativeMessagingFrameReader().maximumIncomingMessageByteCount == NativeMessagingFrame.maximumExtensionMessageByteCount)
    }

    // Messages completed before an oversize length in the same read are still returned;
    // the refusal comes with the next read, and stays.
    @Test func returnsTheMessagesBeforeAnOversizeLengthThenRefuses() throws {
        var reader = NativeMessagingFrameReader(maximumIncomingMessageByteCount: 8)
        let oversizeLength = withUnsafeBytes(of: UInt32(9)) { Data($0) }
        #expect(try reader.messages(appending: frame("one") + frame("two") + oversizeLength) == [Data("one".utf8), Data("two".utf8)])
        #expect(throws: NativeMessagingFrameError.messageTooLong(byteCount: 9, maximumByteCount: 8)) {
            try reader.messages(appending: Data())
        }
        #expect(throws: NativeMessagingFrameError.self) { try reader.messages(appending: frame("ok")) }
    }

    // The test vector from FINDINGS §33: this public key gave this id in a running browser.
    @Test func theExtensionIDComesFromTheCommittedPublicKey() {
        #expect(BrowserExtensionIdentity.extensionID == "kfdeclbmfkaeleegmcjnedngclaccfog")
        #expect(BrowserExtensionIdentity.origin == "chrome-extension://kfdeclbmfkaeleegmcjnedngclaccfog/")
    }

    // The browser derives the id from `BrowserExtension/manifest.json`'s `key`, so it must be
    // the key the host manifest's `allowed_origins` is derived from.
    @Test func theExtensionsManifestCarriesTheCommittedPublicKey() throws {
        struct ExtensionManifest: Decodable {
            let key: String
        }
        let manifestData = try Data(contentsOf: BrowserExtensionFolder.fileURL("manifest.json"))
        #expect(try JSONDecoder().decode(ExtensionManifest.self, from: manifestData).key == BrowserExtensionIdentity.publicKeyBase64)
    }

    @Test func theHostManifestIsTheGoldenFile() throws {
        let hostManifest = try #require(NativeMessagingHostManifest.forBridge(atExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-browser-bridge"))
        #expect(String(decoding: try hostManifest.encodedFileContents(), as: UTF8.self) == """
        {
          "allowed_origins" : [
            "chrome-extension://kfdeclbmfkaeleegmcjnedngclaccfog/"
          ],
          "description" : "Lets the OpenClicky browser extension talk to the OpenClicky app.",
          "name" : "com.openclicky.browser_bridge",
          "path" : "/Applications/OpenClicky.app/Contents/MacOS/openclicky-browser-bridge",
          "type" : "stdio"
        }
        """)
        #expect(hostManifest.fileName == "com.openclicky.browser_bridge.json")
        #expect(NativeMessagingHostManifest.forBridge(atExecutablePath: "OpenClicky.app/Contents/MacOS/bridge") == nil)
    }

    @Test(arguments: [
        (BrowserFamily.chrome, "Google/Chrome"),
        (.chromeBeta, "Google/Chrome Beta"),
        (.chromeDev, "Google/Chrome Dev"),
        (.chromeCanary, "Google/Chrome Canary"),
        (.edge, "Microsoft Edge"),
        (.edgeBeta, "Microsoft Edge Beta"),
        (.edgeDev, "Microsoft Edge Dev"),
        (.edgeCanary, "Microsoft Edge Canary"),
        (.brave, "BraveSoftware/Brave-Browser"),
    ])
    func eachBrowserReadsTheManifestFromItsDefaultUserDataFolder(browserFamily: BrowserFamily, userDataFolderPath: String) throws {
        let applicationSupportFolderURL = URL(filePath: "/Users/someone/Library/Application Support", directoryHint: .isDirectory)
        let hostManifest = try #require(NativeMessagingHostManifest.forBridge(atExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/bridge"))
        #expect(browserFamily.hostManifestURL(for: hostManifest, inApplicationSupportFolder: applicationSupportFolderURL).path(percentEncoded: false)
            == "/Users/someone/Library/Application Support/\(userDataFolderPath)/NativeMessagingHosts/com.openclicky.browser_bridge.json")
    }
}
