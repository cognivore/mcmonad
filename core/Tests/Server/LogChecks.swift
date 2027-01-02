import CoreGraphics
import CryptoKit
import Foundation
import MCWindowModel
@testable import MCWindowServer
import os
import Testing

enum LogChecks {
    @Test static func focusAndFrameFormatExactFieldsAndIndependentSequences() {
        let focusSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let frameSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)

        let focusMin = traceLine(
            "FOCUS", sequence: focusSeq, source: FocusLog.Source.cmdFocusWindow.rawValue,
            windowId: nil, pid: nil, detail: "axTrusted=YES",
            tHash: nil, result: nil, extra: nil
        )
        #expect(focusMin == "FOCUS seq=1 src=cmdFocusWindow wid=- pid=- axTrusted=YES")

        let frameMin = traceLine(
            "FRAME", sequence: frameSeq, source: FrameLog.Source.cmdSetFramesBegin.rawValue,
            windowId: nil, pid: nil, detail: "rect=-",
            tHash: nil, result: nil, extra: "count=3"
        )
        #expect(frameMin == "FRAME seq=1 src=cmdSetFramesBegin wid=- pid=- rect=- count=3")

        let focusFull = traceLine(
            "FOCUS", sequence: focusSeq, source: FocusLog.Source.cmdFocusSLPS.rawValue,
            windowId: 42, pid: 99, detail: "axTrusted=NO",
            tHash: "0123abcd", result: "ok", extra: "osStatus=0"
        )
        #expect(focusFull == "FOCUS seq=2 src=cmdFocusSLPS wid=42 pid=99 axTrusted=NO tHash=0123abcd result=ok osStatus=0")

        let rect = CGRect(x: -12.0, y: 705.5, width: 1146.0, height: 300.0).compactDescription
        #expect(rect == "(-12,705.5,1146,300)")
        #expect(CGRect(x: 0.0, y: -0.5, width: 12.3, height: 1.0).compactDescription == "(0,-0.5,12.3,1)")

        let frameFull = traceLine(
            "FRAME", sequence: frameSeq, source: FrameLog.Source.verified.rawValue,
            windowId: 7, pid: 11, detail: "rect=\(rect)",
            tHash: "deadbeef", result: "obeyed", extra: "want=(-12,705.5,1146,300)"
        )
        #expect(frameFull == "FRAME seq=2 src=verified wid=7 pid=11 rect=(-12,705.5,1146,300) tHash=deadbeef result=obeyed want=(-12,705.5,1146,300)")

        let wrapping = OSAllocatedUnfairLock<UInt64>(initialState: .max)
        #expect(traceLine(
            "FOCUS", sequence: wrapping, source: FocusLog.Source.cmdFocusKey.rawValue,
            windowId: 1, pid: 2, detail: "axTrusted=YES", tHash: nil, result: nil, extra: nil
        ) == "FOCUS seq=0 src=cmdFocusKey wid=1 pid=2 axTrusted=YES")
        #expect(traceLine(
            "FOCUS", sequence: wrapping, source: FocusLog.Source.cmdFocusKey.rawValue,
            windowId: 1, pid: 2, detail: "axTrusted=YES", tHash: nil, result: nil, extra: nil
        ) == "FOCUS seq=1 src=cmdFocusKey wid=1 pid=2 axTrusted=YES")
    }

    @Test static func traceSequencesStayUniqueAndContiguousUnderConcurrency() async {
        let sequence = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let tasks = 8
        let perTask = 64
        let seen: [UInt64] = await withTaskGroup(of: [UInt64].self) { group in
            for _ in 0..<tasks {
                group.addTask {
                    var numbers: [UInt64] = []
                    numbers.reserveCapacity(perTask)
                    for _ in 0..<perTask {
                        let line = traceLine(
                            "FOCUS", sequence: sequence,
                            source: FocusLog.Source.skylightFrontmost.rawValue,
                            windowId: nil, pid: 7, detail: "axTrusted=YES",
                            tHash: nil, result: nil, extra: nil
                        )
                        let parts = line.split(separator: " ")
                        if parts.count >= 2, parts[0] == "FOCUS", parts[1].hasPrefix("seq="),
                           let number = UInt64(parts[1].dropFirst(4)) {
                            numbers.append(number)
                        }
                    }
                    return numbers
                }
            }
            var all: [UInt64] = []
            for await batch in group { all.append(contentsOf: batch) }
            return all
        }
        #expect(seen.count == tasks * perTask)
        #expect(Set(seen) == Set(1...UInt64(tasks * perTask)))
    }

    @Test static func titleHashRedactsAndSaltsWithTruncatedSHA256() {
        let saltA = Data("process-salt-aaa".utf8)
        let saltB = Data("process-salt-bbb".utf8)
        let secret = "Confidential Merger Agreement 2027"

        #expect(TitleHash.digest("", salt: saltA) == TitleHash.empty)

        let expected = SHA256.hash(data: saltA + Data(secret.utf8))
            .prefix(4).map { String(format: "%02x", $0) }.joined()
        let first = TitleHash.digest(secret, salt: saltA)
        let repeatSame = TitleHash.digest(secret, salt: saltA)
        let otherRun = TitleHash.digest(secret, salt: saltB)
        let processSalted = TitleHash.digest(secret)

        #expect(first == expected)
        #expect(first == repeatSame)
        #expect(first != otherRun)
        #expect(processSalted == TitleHash.digest(secret))
        for hash in [first, otherRun, processSalted] {
            #expect(hash.count == 8)
            #expect(hash.allSatisfy { "0123456789abcdef".contains($0) })
            #expect(hash != TitleHash.empty && hash != TitleHash.axerr)
            #expect(!hash.contains("Confidential") && !hash.contains("Merger"))
        }
    }

    @MainActor @Test static func titleCacheHonorsInvalidationAndOwnerChanges() {
        let id: UInt32 = 404
        defer { TitleHash.invalidate(windowId: id) }
        var reads = 0
        var discoveries = 0
        var title: String?
        func lookup(_ pid: pid_t? = nil) -> String {
            TitleHash.hash(windowId: id, pid: pid, resolvePid: { _ in
                discoveries += 1
                return 22
            }, readTitle: { _, _ in
                reads += 1
                return title
            })
        }
        #expect(lookup(11) == TitleHash.axerr)
        title = "Draft 1"
        #expect(lookup(11) == TitleHash.digest("Draft 1"))
        title = "Draft 2"
        #expect(lookup(11) == TitleHash.digest("Draft 1"))
        #expect(reads == 2 && discoveries == 0)
        #expect(lookup(22) == TitleHash.digest("Draft 2"))
        title = nil
        #expect(lookup(33) == TitleHash.axerr)
        #expect(lookup() == TitleHash.axerr)
        title = ""
        #expect(lookup() == TitleHash.empty)
        title = "Draft 3"
        #expect(lookup() == TitleHash.empty)
        TitleHash.invalidate(windowId: id)
        #expect(lookup() == TitleHash.digest("Draft 3"))
        #expect(reads == 7 && discoveries == 3)
    }
}
