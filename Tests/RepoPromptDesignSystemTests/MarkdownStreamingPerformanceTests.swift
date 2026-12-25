import AppKit
import Markdown
import QuartzCore
@testable import RepoPromptDesignSystem
import SwiftUI
import XCTest

@MainActor
final class MarkdownStreamingPerformanceTests: XCTestCase {
    func testChunkPlannerIsAppendStableAndMatchesFullScan() {
        let paragraph = String(repeating: "Alpha beta gamma delta epsilon zeta eta theta.\n", count: 8) + "\n"
        let prefix = String(repeating: paragraph, count: 35)
        let extended = prefix + String(repeating: paragraph, count: 35)

        let prefixOffsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: prefix)
        let extendedOffsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: extended)

        XCTAssertFalse(prefixOffsets.isEmpty)
        XCTAssertGreaterThan(extendedOffsets.count, prefixOffsets.count)
        XCTAssertEqual(Array(extendedOffsets.prefix(prefixOffsets.count)), prefixOffsets)

        let incrementalCache = MarkdownChunkPlanCache()
        let firstPlan = incrementalCache.plan(for: prefix)
        let secondPlan = incrementalCache.plan(for: extended)
        let fullScan = MarkdownChunkPlanner.slices(for: extended, frozenEndOffsets: extendedOffsets)

        XCTAssertEqual(firstPlan.frozen.map(\.endUTF8), prefixOffsets)
        XCTAssertEqual(secondPlan.frozen, fullScan.frozen)
        XCTAssertEqual(secondPlan.tail, fullScan.tail)
        XCTAssertEqual((secondPlan.frozen.map(\.text) + [secondPlan.tail.text]).joined(), extended)
    }

    func testChunkPlannerDoesNotSplitInsideFencedCodeBlockOrPipeTable() {
        let paragraph = String(repeating: "Intro paragraph line with steady prose content.\n", count: 8) + "\n"
        let leadIn = String(repeating: paragraph, count: 21)
        let innerFence = "```\n\n" + String(repeating: "let value = compute(1, 2, 3)\n\n", count: 180)
        let fencedCode = "````swift\n" + innerFence + "````\n\n"
        let pipeTable = "Col A | Col B\n--- | ---\n" + String(repeating: "row | val\n", count: 140) + "\n"
        let tail = String(repeating: paragraph, count: 25)
        let document = leadIn + fencedCode + pipeTable + tail

        let offsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: document)
        let plan = MarkdownChunkPlanner.slices(for: document, frozenEndOffsets: offsets)
        XCTAssertFalse(plan.frozen.isEmpty)

        let fenceStart = leadIn.utf8.count
        let fenceEnd = fenceStart + fencedCode.utf8.count
        let tableStart = fenceEnd
        let tableEnd = tableStart + pipeTable.utf8.count
        XCTAssertTrue(offsets.contains(where: { $0 < fenceStart }))
        XCTAssertTrue(offsets.contains(where: { $0 > tableEnd }))

        for slice in plan.frozen {
            let cut = slice.endUTF8
            XCTAssertFalse(cut > fenceStart && cut < fenceEnd, "Split cut \(cut) fell inside fenced code block [\(fenceStart), \(fenceEnd))")
            XCTAssertFalse(cut > tableStart && cut < tableEnd, "Split cut \(cut) fell inside pipe table [\(tableStart), \(tableEnd))")
        }
    }

    func testChunkPlanCacheRequiresAnExactFrozenPrefix() throws {
        let original = String(repeating: String(repeating: "a", count: 299) + "\n\n", count: 40)
        let cache = MarkdownChunkPlanCache()
        let originalPlan = cache.plan(for: original)
        let firstSlice = try XCTUnwrap(originalPlan.frozen.first)

        let changedOffset = 1024
        XCTAssertLessThan(changedOffset, firstSlice.endUTF8 - 32)
        var editedBytes = Array(original.utf8)
        editedBytes[changedOffset] = 0x62
        let edited = String(decoding: editedBytes, as: UTF8.self)
        let editedPlan = cache.plan(for: edited)
        XCTAssertFalse(editedPlan.frozen.isEmpty)
        XCTAssertTrue((editedPlan.frozen.map(\.text) + [editedPlan.tail.text]).joined().utf8.elementsEqual(editedBytes))
    }

    func testChunkPlannerKeepsSetextHeadingAndLateReferenceDefinitionIntact() {
        let heading = String(repeating: "x", count: 8200) + "\n---\n\n"
        let paragraphs = String(repeating: String(repeating: "tail ", count: 80) + "\n\n", count: 36)
        let setextOffsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: heading + paragraphs)
        XCTAssertFalse(setextOffsets.isEmpty)
        XCTAssertTrue(setextOffsets.allSatisfy { $0 >= heading.utf8.count })

        let referenceText = "Read [the reference][link].\n\n" + paragraphs
        let cache = MarkdownChunkPlanCache()
        XCTAssertFalse(cache.plan(for: referenceText).frozen.isEmpty)
        let withDefinition = referenceText + "[link]: https://example.com\n"
        let linkedPlan = cache.plan(for: withDefinition)
        XCTAssertTrue(linkedPlan.frozen.isEmpty)
        XCTAssertEqual(linkedPlan.tail.text, withDefinition)
    }

    func testFrozenChunkCompilerPreservesParagraphSeparation() {
        var compiler = EnhancedMarkdownCompiler()
        let expected = compiler.attributedString(from: Document(parsing: "First paragraph.\n\nNext paragraph.")).string
        compiler.preservesTrailingParagraphBreak = true
        let frozen = compiler.attributedString(from: Document(parsing: "First paragraph.\n\n")).string
        compiler.preservesTrailingParagraphBreak = false
        let tail = compiler.attributedString(from: Document(parsing: "Next paragraph.")).string
        XCTAssertEqual(frozen + tail, expected)
    }

    func testCompiledAttributionCachePreservesTheSourceTextEncoding() {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        XCTAssertEqual(composed, decomposed)
        let composedKey = MarkdownRenderSignature(
            text: composed, fontSize: 14, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        let decomposedKey = MarkdownRenderSignature(
            text: decomposed, fontSize: 14, forceTextColor: nil, useMonospaced: false, bareURLLinkificationPolicy: .disabled
        )
        let cache = MarkdownCompiledAttributionCache()
        cache.store(NSAttributedString(string: composed), for: composedKey)
        XCTAssertNotNil(cache.lookup(composedKey))
        XCTAssertNil(cache.lookup(decomposedKey))
    }

    func testCompiledAttributionCacheKeysTheActualCodeAppearance() {
        let source = "```swift\nlet value = 1\n```"
        let document = Document(parsing: source)
        let cache = MarkdownCompiledAttributionCache()
        var compiler = EnhancedMarkdownCompiler()

        let lightSignature = MarkdownRenderSignature(
            text: source, fontSize: 13, forceTextColor: nil, useMonospaced: false,
            bareURLLinkificationPolicy: .disabled, darkCodeHighlighting: false
        )
        compiler.darkCodeHighlighting = lightSignature.darkCodeHighlighting
        let light = compiler.attributedString(from: document)
        cache.store(light, for: lightSignature)

        let darkSignature = MarkdownRenderSignature(
            text: source, fontSize: 13, forceTextColor: nil, useMonospaced: false,
            bareURLLinkificationPolicy: .disabled, darkCodeHighlighting: true
        )
        XCTAssertNil(cache.lookup(darkSignature))
        compiler.darkCodeHighlighting = darkSignature.darkCodeHighlighting
        let dark = compiler.attributedString(from: document)
        let lightColor = light.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let darkColor = dark.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertNotNil(lightColor)
        XCTAssertNotNil(darkColor)
        XCTAssertNotEqual(lightColor, darkColor)
    }

    func testCompiledAttributionCacheStoresLooksUpAndBoundsEntries() {
        let cache = MarkdownCompiledAttributionCache()
        let signature = MarkdownRenderSignature(
            text: "Hello **world**",
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let compiled = NSAttributedString(string: "Hello world")

        XCTAssertNil(cache.lookup(signature))
        cache.store(compiled, for: signature)
        XCTAssertTrue(cache.lookup(signature) === compiled)

        for index in 0 ..< 1024 {
            let sig = MarkdownRenderSignature(
                text: "Entry \(index) payload",
                fontSize: 13,
                forceTextColor: nil,
                useMonospaced: false,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            )
            cache.store(NSAttributedString(string: sig.text), for: sig)
        }
        // Original oldest entry must have been evicted under the 1024-entry LRU ceiling.
        XCTAssertNil(cache.lookup(signature))
    }

    func testCompiledAttributionCacheEvictsInABatchInsteadOfScanningEveryInsert() {
        let cache = MarkdownCompiledAttributionCache()
        func makeSignature(_ index: Int) -> MarkdownRenderSignature {
            MarkdownRenderSignature(
                text: "Batch entry \(index)",
                fontSize: 13,
                forceTextColor: nil,
                useMonospaced: false,
                bareURLLinkificationPolicy: .httpHTTPSOnly
            )
        }

        for index in 0 ..< 1024 {
            let sig = makeSignature(index)
            cache.store(NSAttributedString(string: sig.text), for: sig)
        }
        XCTAssertEqual(cache.count, 1024)
        XCTAssertEqual(cache.evictionCount, 0)

        // Touch the oldest entry so LRU promotion keeps it across the batch eviction.
        let promoted = makeSignature(0)
        XCTAssertNotNil(cache.lookup(promoted))

        let overflow = makeSignature(1024)
        cache.store(NSAttributedString(string: overflow.text), for: overflow)
        XCTAssertEqual(cache.evictionCount, 1)
        XCTAssertEqual(cache.count, 768)
        XCTAssertNotNil(cache.lookup(promoted))
        XCTAssertNil(cache.lookup(makeSignature(1)))
        XCTAssertNil(cache.lookup(makeSignature(257)))
        XCTAssertNotNil(cache.lookup(makeSignature(258)))

        // The next 256 inserts fit into the freed headroom without another eviction scan.
        for index in 1025 ..< 1281 {
            let sig = makeSignature(index)
            cache.store(NSAttributedString(string: sig.text), for: sig)
        }
        XCTAssertEqual(cache.count, 1024)
        XCTAssertEqual(cache.evictionCount, 1)

        // One more insert triggers the second batch eviction.
        let secondOverflow = makeSignature(1281)
        cache.store(NSAttributedString(string: secondOverflow.text), for: secondOverflow)
        XCTAssertEqual(cache.evictionCount, 2)
        XCTAssertEqual(cache.count, 768)
    }

    func testMeasuredHeightCacheReusesMatchingWidthAndDoesNotRetainOwner() {
        let cache = AttributedTextMeasuredHeightCache()
        let first = NSAttributedString(string: "Measured text")
        cache.store(42.5, for: first, width: 640)
        XCTAssertEqual(cache.lookup(first, width: 640), 42.5)
        XCTAssertNil(cache.lookup(first, width: 500))

        weak var weakTransient: NSAttributedString?
        autoreleasepool {
            let transient = NSAttributedString(string: "Ephemeral measured text")
            weakTransient = transient
            cache.store(18.0, for: transient, width: 640)
            XCTAssertEqual(cache.lookup(transient, width: 640), 18.0)
        }
        XCTAssertNil(weakTransient, "AttributedTextMeasuredHeightCache must not strongly retain NSAttributedString keys")
    }

    func testMeasuredHeightCacheEvictsInABatchInsteadOfScanningEveryInsert() {
        let cache = AttributedTextMeasuredHeightCache()
        var owners: [NSAttributedString] = []
        owners.reserveCapacity(1282)

        for index in 0 ..< 1024 {
            let attributed = NSAttributedString(string: "Height \(index)")
            owners.append(attributed)
            cache.store(CGFloat(20 + index), for: attributed, width: 640)
        }
        XCTAssertEqual(cache.count, 1024)
        XCTAssertEqual(cache.evictionCount, 0)

        // Touch the oldest entry so LRU promotion keeps it across the batch eviction.
        XCTAssertEqual(cache.lookup(owners[0], width: 640), 20)

        let overflow = NSAttributedString(string: "Height 1024")
        owners.append(overflow)
        cache.store(1044, for: overflow, width: 640)
        XCTAssertEqual(cache.evictionCount, 1)
        XCTAssertEqual(cache.count, 768)
        XCTAssertEqual(cache.lookup(owners[0], width: 640), 20)
        XCTAssertNil(cache.lookup(owners[1], width: 640))
        XCTAssertNil(cache.lookup(owners[257], width: 640))
        XCTAssertEqual(cache.lookup(owners[258], width: 640), 278)

        // The next 256 inserts fit into the freed headroom without another eviction scan.
        for index in 1025 ..< 1281 {
            let attributed = NSAttributedString(string: "Height \(index)")
            owners.append(attributed)
            cache.store(CGFloat(20 + index), for: attributed, width: 640)
        }
        XCTAssertEqual(cache.count, 1024)
        XCTAssertEqual(cache.evictionCount, 1)

        let secondOverflow = NSAttributedString(string: "Height 1281")
        owners.append(secondOverflow)
        cache.store(1301, for: secondOverflow, width: 640)
        XCTAssertEqual(cache.evictionCount, 2)
        XCTAssertEqual(cache.count, 768)
    }

    func testStreamingCompilePolicyAndAppendDelta() {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let baseText = String(repeating: "a", count: 12000)
        let appendedText = baseText + " line\nmore\n"
        let prev = MarkdownRenderSignature(
            text: baseText,
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )
        let next = MarkdownRenderSignature(
            text: appendedText,
            fontSize: 13,
            forceTextColor: nil,
            useMonospaced: false,
            bareURLLinkificationPolicy: .httpHTTPSOnly
        )

        let delta = MarkdownStreamingAppendDelta.between(previous: prev, requested: next)
        XCTAssertEqual(delta, MarkdownStreamingAppendDelta(appendedCharacterCount: 11, appendedNewlineCount: 2))

        let throttled = MarkdownStreamingCompilePolicy.decision(
            cadence: .streamingCoalesced,
            hasCompiledText: true,
            lastPublishedSignature: prev,
            requestedSignature: next,
            lastPublishedAt: now.addingTimeInterval(-0.005),
            now: now
        )
        if case let .compileAfter(delay) = throttled {
            XCTAssertGreaterThan(delay, 0)
        } else {
            XCTFail("Expected throttled .compileAfter decision for large streaming append within minimum interval, got \(throttled)")
        }

        let immediate = MarkdownStreamingCompilePolicy.decision(
            cadence: .streamingCoalesced,
            hasCompiledText: true,
            lastPublishedSignature: prev,
            requestedSignature: next,
            lastPublishedAt: now.addingTimeInterval(-0.05),
            now: now
        )
        XCTAssertEqual(immediate, .compileNow)
    }

    func testCodeBlockTextViewKeepsBackingSublayersSynchronousWhileAttached() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let textView = CodeBlockTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.wantsLayer = true
        window.contentView?.addSubview(textView)

        guard let hostLayer = textView.layer else {
            XCTFail("Expected layer-backed CodeBlockTextView")
            return
        }
        let child = CALayer()
        child.drawsAsynchronously = true
        hostLayer.addSublayer(child)
        XCTAssertFalse(child.drawsAsynchronously, "Sublayers attached to CodeBlockTextView must be forced synchronous")

        child.drawsAsynchronously = true
        XCTAssertFalse(child.drawsAsynchronously, "Subsequent async toggles on attached sublayers must be reset to synchronous")

        textView.removeFromSuperview()
        child.drawsAsynchronously = true
        XCTAssertTrue(child.drawsAsynchronously, "Observers must detach once the text view leaves its window")
    }

    func testMakeTextKit1ConfiguresContainerAndMentionTextViewKeepsSublayersSynchronous() {
        let tk1 = CodeBlockTextView.makeTextKit1(containerWidth: 512)
        XCTAssertNotNil(tk1.layoutManager)
        XCTAssertEqual(tk1.layoutManager?.allowsNonContiguousLayout, false)
        XCTAssertEqual(tk1.textContainer?.widthTracksTextView, false)
        XCTAssertEqual(tk1.textContainer?.lineFragmentPadding, 0)
        XCTAssertEqual(tk1.textContainer?.containerSize.width ?? 0, 512, accuracy: 0.5)

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let mention = MentionTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        mention.wantsLayer = true
        window.contentView?.addSubview(mention)
        guard let hostLayer = mention.layer else {
            XCTFail("Expected layer-backed MentionTextView")
            return
        }
        let child = CALayer()
        child.drawsAsynchronously = true
        hostLayer.addSublayer(child)
        XCTAssertFalse(child.drawsAsynchronously)
        mention.removeFromSuperview()
        child.drawsAsynchronously = true
        XCTAssertTrue(child.drawsAsynchronously)
    }
}
