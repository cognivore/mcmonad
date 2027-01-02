import CoreGraphics
import CryptoKit
import Foundation
import MCWindowModel
@testable import MCWindowServer
import Testing

enum LogChecks {
    @Test static func focusAndFrameFormatExactFieldsAndIndependentSequences() throws {
        let log = WindowTrace()
        let target = try #require(WindowTarget(observed: (42, 99)))
        let focusMin = log.line(.focus(.cmdFocusWindow), trusted: { true })
        #expect(focusMin == "FOCUS seq=1 src=cmdFocusWindow wid=- pid=- axTrusted=YES")

        let frameMin = log.line(.frame(.cmdSetFramesBegin), extra: "count=3", trusted: {
            Issue.record("A frame must not probe Accessibility trust.")
            return false
        })
        #expect(frameMin == "FRAME seq=1 src=cmdSetFramesBegin wid=- pid=- rect=- count=3")

        let focusFull = log.line(.focus(.cmdFocusSLPS), .window(target, .empty),
                                 result: "ok", extra: "osStatus=0", trusted: { false })
        #expect(focusFull == "FOCUS seq=2 src=cmdFocusSLPS wid=42 pid=99 axTrusted=NO tHash=empty result=ok osStatus=0")

        let rect = CGRect(x: -12.0, y: 705.5, width: 1146.0, height: 300.0)
        #expect(rect.compactDescription == "(-12,705.5,1146,300)")
        #expect(CGRect(x: 0.0, y: -0.5, width: 12.3, height: 1.0).compactDescription == "(0,-0.5,12.3,1)")

        let hash = TitleHash.digest("Confidential Merger Agreement 2027")
        let frameFull = log.line(.frame(.verified, rect), .window(target, hash),
                                 result: "obeyed", extra: "want=(-12,705.5,1146,300)")
        #expect(frameFull == "FRAME seq=2 src=verified wid=42 pid=99 rect=(-12,705.5,1146,300) tHash=\(hash.value) result=obeyed want=(-12,705.5,1146,300)")
        let unresolved = log.line(.frame(.observed), .unresolved(7), result: "no-bounds")
        #expect(unresolved == "FRAME seq=3 src=observed wid=7 pid=- rect=- result=no-bounds")
        let process = log.line(.focus(.skylightFrontmost), .process(11), trusted: { true })
        #expect(process == "FOCUS seq=3 src=skylightFrontmost wid=- pid=11 axTrusted=YES")

        let wrapping = WindowTrace(start: .max)
        for expected in [0, 1] {
            let line = wrapping.line(.focus(.cmdFocusKey), .window(target), trusted: { true })
            #expect(line == "FOCUS seq=\(expected) src=cmdFocusKey wid=42 pid=99 axTrusted=YES")
        }
    }

    @Test static func traceSequencesStayUniqueAndContiguousUnderConcurrency() async {
        let log = WindowTrace()
        let tasks = 8
        let perTask = 64
        let seen: [UInt64] = await withTaskGroup(of: [UInt64].self) { group in
            for _ in 0..<tasks {
                group.addTask {
                    var numbers: [UInt64] = []
                    numbers.reserveCapacity(perTask)
                    for _ in 0..<perTask {
                        let line = log.line(.focus(.skylightFrontmost), .process(7), trusted: { true })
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

        #expect(first.value == expected)
        #expect(first == repeatSame)
        #expect(first != otherRun)
        #expect(processSalted == TitleHash.digest(secret))
        for hash in [first, otherRun, processSalted] {
            #expect(hash.value.count == 8)
            #expect(hash.value.allSatisfy { "0123456789abcdef".contains($0) })
            #expect(hash != TitleHash.empty && hash != TitleHash.axerr)
            #expect(!hash.value.contains("Confidential") && !hash.value.contains("Merger"))
        }
    }

    @MainActor @Test static func titleCacheHonorsInvalidationAndOwnerChanges() {
        let id: UInt32 = 404
        defer { TitleHash.invalidate(windowId: id) }
        var reads = 0
        var title: String?
        func lookup(_ pid: pid_t) -> TitleHash {
            guard let target = WindowTarget(observed: (id, pid)) else { return TitleHash.axerr }
            return TitleHash.hash(target) { window, owner in
                #expect(window == id && owner == pid)
                reads += 1
                return title
            }
        }
        #expect(lookup(11) == TitleHash.axerr)
        title = "Draft 1"
        #expect(lookup(11) == TitleHash.digest("Draft 1"))
        title = "Draft 2"
        #expect(lookup(11) == TitleHash.digest("Draft 1"))
        #expect(reads == 2)
        #expect(lookup(22) == TitleHash.digest("Draft 2"))
        title = nil
        #expect(lookup(33) == TitleHash.axerr)
        #expect(lookup(22) == TitleHash.axerr)
        title = ""
        #expect(lookup(22) == TitleHash.empty)
        title = "Draft 3"
        #expect(lookup(22) == TitleHash.empty)
        TitleHash.invalidate(windowId: id)
        #expect(lookup(22) == TitleHash.digest("Draft 3"))
        #expect(reads == 7)
    }
}
