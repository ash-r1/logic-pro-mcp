@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing

@testable import LogicProMCP

/// Regions the caller names: select, mute, cut at positions; and the position and the focus read around them.
@Suite("Regions named by the caller")
struct RegionTargetTests {
    typealias Project = RegionEditCommandTests.Project

    /// A project whose AXSelected write toggles, as Logic's does.
    private func runtime(_ p: Project) -> AXLogicProElements.Runtime {
        p.b.makeLogicRuntime(appElement: p.app, setAttributeHandler: { element, name, value in
            if CFEqual(element, p.tracksArea), name == kAXFocusedAttribute as String {
                p.b.setAttribute(p.app, kAXFocusedUIElementAttribute as String, p.tracksArea)
            }
            if name == kAXSelectedAttribute as String, p.regions.contains(where: { CFEqual($0, element) }) {
                p.b.setAttribute(element, name, !p.isSelected(element))
            } else { p.b.setAttribute(element, name, value) }
            return true
        }, performActionHandler: { item, action in
            guard action == kAXPressAction as String else { return true }
            let name = p.b.attributeValue(item, kAXTitleAttribute as String) as? String ?? "?"
            p.pressed.append(name); p.effect?(name)
            return true
        })
    }
    private func process(_ p: Project) -> ProcessUtils.Runtime {
        .init(logicProPID: { 4242 }, fallbackLogicProPID: { 4242 }, logicProRunning: { true }, activateLogicPro: { false },
              logicIsFrontmost: { p.front }, logicProBundleURL: { nil })
    }
    private func song() -> Project {
        let p = Project(regions: [("Lead", 0, 1, 5, false), ("Lead", 0, 5, 9, true), ("Bass", 1, 1, 9, true)])
        // A track header's Mute and Solo, both off.
        for row in 0..<2 {
            let mute = p.b.element(700 + row), solo = p.b.element(710 + row)
            for (e, label) in [(mute, "Mute"), (solo, "Solo")] {
                p.b.setAttribute(e, kAXRoleAttribute as String, kAXCheckBoxRole); p.b.setAttribute(e, kAXDescriptionAttribute as String, label)
                p.b.setAttribute(e, kAXValueAttribute as String, 0)
            }
            p.b.setChildren(p.b.element(10 + row), [p.b.element(20 + row), mute, solo])
        }
        return p
    }
    private func json(_ result: ChannelResult) -> [String: Any] { sharedJSONObject(result.message) ?? [:] }
    private func names(_ p: Project) -> [String] {
        p.regions.map { p.b.attributeValue($0, kAXDescriptionAttribute as String) as? String ?? "" }
    }

    // MARK: Positions

    /// The sentences are Logic's own row; the units its plural rows. Parts that are 1 are not written.
    @Test(arguments: [
        ("リージョンの開始位置は54 小節 4 拍 2 ディビジョン 106 ティック 、終了位置は111 小節 176 ティック です。コード: 1 小節 2 拍", "54.4.2.106", "111.1.1.176"),
        ("リージョンの開始位置は6 小節 、終了位置は10 小節 です。", "6.1.1.1", "10.1.1.1"),
        ("Region starts at 1 bar and ends at 5 bars 3 beats, MIDI region.", "1.1.1.1", "5.3.1.1"),
        ("Region beginnt bei 1 Takt 2 Schläge und endet bei 2 Takte 3 Rasterwerte 7 Ticks", "1.2.1.1", "2.1.3.7"),
        ("리전은 1 마디 3 비트 에서 시작하여 5 마디 에서 끝납니다.", "1.3.1.1", "5.1.1.1"),
    ])
    func aSpanReadsToTheTick(_ help: String, _ start: String, _ end: String) throws {
        let span = try #require(RegionPosition.span(in: help))
        #expect(span.start.description == start)
        #expect(span.end.description == end)
    }

    @Test func anUnknownUnitIsNoPosition() {
        #expect(RegionPosition.span(in: "Region starts at 1 bar 2 wobbles and ends at 5 bars") == nil)
        #expect(RegionPosition("54.4.2") == nil)
        #expect(RegionPosition("0.1.1.1") == nil)
    }

    // MARK: List

    @Test func projectScopeKeepsRegionsOutOfView() throws {
        let p = song()
        p.b.setAttribute(p.regions[2], kAXPositionAttribute as String, axPoint(9_000, 148))
        p.b.setAttribute(p.regions[0], kAXDescriptionAttribute as String, "Lead, muted")
        let visible = json(AccessibilityChannel.defaultGetRegions(runtime: runtime(p)))
        #expect((visible["regions"] as? [Any])?.count == 2)
        let whole = json(AccessibilityChannel.defaultGetRegions(scope: .project, runtime: runtime(p)))
        let regions = try #require(whole["regions"] as? [[String: Any]])
        #expect(regions.count == 3)
        #expect(try #require(whole["complete"] as? Bool))
        let muted = regions.compactMap { $0["muted"] as? Bool }
        #expect(muted == [true, false, false])
        #expect(regions[1]["start"] as? String == "5.1.1.1")
    }

    // MARK: Select

    @Test func theNamedRegionBecomesTheOnlySelectedOne() async throws {
        let p = song()
        let reply = json(await AccessibilityChannel.defaultSelectRegion(track: 0, region: .init(startBar: 1), runtime: runtime(p)))
        #expect(reply["state"] as? String == "A")
        #expect(p.regions.map(p.isSelected) == [true, false, false])
        #expect((reply["selected"] as? [[String: Any]])?.first?["end"] as? String == "5.1.1.1")
    }

    @Test func aNameTwoRegionsShareSelectsNothing() async {
        let p = song()
        let reply = json(await AccessibilityChannel.defaultSelectRegion(track: 0, region: .init(name: "Lead"), runtime: runtime(p)))
        #expect(reply["error"] as? String == "ambiguous_target_name")
        #expect((reply["regions_on_track"] as? [Any])?.count == 2)
        #expect(p.regions.map(p.isSelected) == [false, true, true])
    }

    // MARK: Mute

    private func mute(_ p: Project, _ muted: Bool, _ bars: [Int], assigned: Bool = true, works: Bool = true) async -> [String: Any] {
        let keys = AXMouseHelper.Runtime(postMouseEvent: { _, _, _ in false }, postKeyEvent: { _ in false }, postUnicodeScalar: { _ in false },
            sleepMicros: { _ in }, postFlaggedKeyEvent: { code, flags in
                p.pressed.append("\(code)|\(flags == .maskControl)")
                guard works else { return true }
                for region in p.regions where p.isSelected(region) {
                    let name = p.b.attributeValue(region, kAXDescriptionAttribute as String) as? String ?? ""
                    let plain = AXLocalePolicy.regionNameWithoutMute(name)
                    p.b.setAttribute(region, kAXDescriptionAttribute as String, plain == name ? name + ", muted" : plain)
                }
                return true
            })
        return json(await AccessibilityChannel.defaultSetRegionMute(
            track: 0, selectors: bars.map { .init(startBar: $0) }, muted: muted, runtime: runtime(p), processRuntime: process(p),
            keys: keys, keyIsAssigned: { assigned }, seconds: 0.1))
    }

    @Test func onlyRegionsThatReadTheOtherWayAreToggled() async throws {
        let p = song()
        p.b.setAttribute(p.regions[0], kAXDescriptionAttribute as String, "Lead, muted")
        let reply = await mute(p, true, [1, 5])
        #expect(reply["state"] as? String == "A", "\(reply)")
        #expect(reply["changed"] as? Int == 1)
        #expect(names(p) == ["Lead, muted", "Lead, muted", "Bass"])
        #expect(p.pressed == ["46|true"])
        let answer = await mute(p, true, [1, 5])
        #expect(!(try #require(answer["write_attempted"] as? Bool)))
        #expect(await mute(p, false, [5])["state"] as? String == "A")
        #expect(names(p) == ["Lead, muted", "Lead", "Bass"])
        #expect(p.pressed.count == 2)
    }

    @Test func aKeyThatDoesNothingIsStateBAndIsNotSentAgain() async {
        let p = song()
        #expect(await mute(p, true, [1], works: false)["state"] as? String == "B")
        #expect(p.pressed.count == 1)
    }

    @Test func noKeyWithoutProof() async {
        let moved = song()
        #expect(await mute(moved, true, [1], assigned: false)["error"] as? String == "unsupported_state")
        let trackMuted = song(); trackMuted.b.setAttribute(trackMuted.b.element(700), kAXValueAttribute as String, 1)
        #expect(await mute(trackMuted, true, [1])["error"] as? String == "unsupported_state")
        let solo = song(); solo.b.setAttribute(solo.b.element(711), kAXValueAttribute as String, 1)
        #expect(await mute(solo, true, [1])["error"] as? String == "unsupported_state")
        let behind = song(); behind.front = false
        #expect(await mute(behind, true, [1])["error"] as? String == "logic_not_frontmost")
        let missing = song()
        #expect(await mute(missing, true, [1, 77])["error"] as? String == "element_not_found")
        for p in [moved, trackMuted, solo, behind, missing] { #expect(p.pressed.isEmpty) }
    }

    @Test func theMuteKeyIsReadFromLogicsTable() {
        let m: [String: Any] = ["Modifier": 4, "Key": 109, "Flags": 0]
        let shipped: [String: Any] = ["60": m, "634": m, "1630": m, "593": ["Modifier": 4, "Key": 114, "Flags": 0]]
        #expect(RegionMuteKey.isAssigned(shipped, usesShippedKeys: false))
        #expect(!RegionMuteKey.isAssigned(shipped.merging(["9": m]) { a, _ in a }, usesShippedKeys: true))
        #expect(!RegionMuteKey.isAssigned(["60": m], usesShippedKeys: true))
        #expect(RegionMuteKey.isAssigned(nil, usesShippedKeys: true))
        #expect(!RegionMuteKey.isAssigned(nil, usesShippedKeys: false))
    }

    // MARK: Split

    final class Head: @unchecked Sendable { var at = "1.1", moves: [String] = [] }

    /// A split cuts each selected region at the playhead and leaves nothing selected.
    private func split(_ p: Project, _ positions: [String], failAt: String? = nil, wrongBar: Bool = false) async -> ([String: Any], Head) {
        let head = Head()
        p.effect = { _ in
            let bar = Int(head.at.split(separator: ".")[0])! + (wrongBar ? 1 : 0)
            var next: [AXUIElement] = []
            for region in p.regions {
                let help = p.b.attributeValue(region, kAXHelpAttribute as String) as? String ?? ""
                let (from, to) = AccessibilityChannel.parseRegionBars(from: help)
                guard p.isSelected(region) else { next.append(region); continue }
                next += [p.make("Lead", 0, from, bar, false), p.make("Lead", 0, bar, to, false)]
            }
            p.regions = next
        }
        let playhead = AccessibilityChannel.RegionPlayhead(position: { head.at }, move: { position in
            head.moves.append(position)
            if position == failAt { return false }
            head.at = position.split(separator: ".").prefix(2).joined(separator: ".")
            return true
        })
        let reply = json(await AccessibilityChannel.defaultSplitAt(
            track: 0, positions: positions.map { RegionPosition($0)! }, runtime: runtime(p), processRuntime: process(p),
            playhead: playhead, seconds: 0.1))
        return (reply, head)
    }

    @Test func everyPositionIsCutAndTheLastRightPartIsSelected() async {
        let p = song()
        let (reply, head) = await split(p, ["7.1.1.1", "3.1.1.1", "5.1.1.1"])
        #expect(reply["state"] as? String == "A", "\(reply)")
        #expect(reply["cut"] as? [String] == ["3.1.1.1", "7.1.1.1"])
        #expect(reply["already_cut"] as? [String] == ["5.1.1.1"])
        #expect(head.moves == ["3.1.1.1", "7.1.1.1"])
        #expect(p.regions.count == 5)
        #expect(p.regions.filter(p.isSelected).count == 1)
        #expect((reply["selected_right"] as? [[String: Any]])?.first?["start"] as? String == "7.1.1.1")
    }

    @Test func aPositionOutsideEveryRegionCutsNothing() async {
        let p = song()
        let (reply, head) = await split(p, ["3.1.1.1", "40.1.1.1"])
        #expect(reply["error"] as? String == "element_not_found")
        #expect(reply["position"] as? String == "40.1.1.1")
        #expect(p.pressed.isEmpty && head.moves.isEmpty)
    }

    @Test func aFailureNamesWhatWasCut() async throws {
        let p = song()
        let (reply, _) = await split(p, ["3.1.1.1", "7.1.1.1"], failAt: "7.1.1.1")
        #expect(reply["state"] as? String == "B")
        #expect(reply["cut"] as? [String] == ["3.1.1.1"])
        #expect(reply["remaining"] as? [String] == ["7.1.1.1"])
        #expect(try #require(reply["safe_to_retry"] as? Bool))
        let q = song()
        let (first, _) = await split(q, ["3.1.1.1"], failAt: "3.1.1.1")
        #expect(first["state"] as? String == "C")
    }

    @Test func aCutElsewhereStopsTheRest() async throws {
        let p = song()
        let (reply, _) = await split(p, ["3.1.1.1", "7.1.1.1"], wrongBar: true)
        #expect(reply["state"] as? String == "B")
        #expect(!(try #require(reply["safe_to_retry"] as? Bool)))
        #expect(p.pressed.count == 1)
    }

    // MARK: Playhead

    @Test func theDisplayIsSwitchedForTheReadingAndBack() async throws {
        let p = song(), lease = ControlBarDisplayMode.Lease(original: "Beats & Project", window: p.window, windowTitle: nil, document: "x", popup: p.rail)
        final class Display: @unchecked Sendable { var beats = false, restored = 0 }
        let display = Display()
        let reply = json(await AccessibilityChannel.readFullPosition(
            runtime: runtime(p), position: { display.beats ? "54.4.2.106" : "54.4" },
            selectBeats: { display.beats = true; return .switched(lease) }, restore: { _ in display.restored += 1; return .restored }))
        #expect(reply["position"] as? String == "54.4.2.106")
        #expect(try #require(reply["display_mode_restored"] as? Bool))
        #expect(display.restored == 1)
    }

    // MARK: Focus

    private func field(_ p: Project, value: String, above: String?, subrole: String? = nil) {
        let field = p.b.element(800), parent = p.b.element(801)
        p.b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole); p.b.setAttribute(field, kAXValueAttribute as String, value)
        if let subrole { p.b.setAttribute(field, kAXSubroleAttribute as String, subrole) }
        if let above {
            p.b.setAttribute(parent, kAXRoleAttribute as String, kAXLayoutItemRole); p.b.setAttribute(parent, kAXDescriptionAttribute as String, above)
            p.b.setAttribute(field, kAXParentAttribute as String, parent)
        }
        p.b.setAttribute(p.app, kAXFocusedUIElementAttribute as String, field)
    }

    @Test func aFieldIsLeftOnlyWhenNothingIsPending() throws {
        let cases: [(String, String?, String?, String)] = [
            ("Lead", "Lead", nil, "A"), ("Lead", "Lead, muted", nil, "A"), ("", nil, kAXSearchFieldSubrole as String, "A"),
            ("Lea", "Lead", nil, "C"), ("", "Lead", nil, "C"), ("Lead", nil, nil, "C"), ("abc", nil, kAXSearchFieldSubrole as String, "C"),
        ]
        for (value, above, subrole, state) in cases {
            let p = song(); field(p, value: value, above: above, subrole: subrole)
            let reply = json(AccessibilityChannel.defaultReleaseFocus(runtime: runtime(p)))
            #expect(reply["state"] as? String == state, "\(value) \(above ?? "-"): \(reply)")
            let focus = p.b.attributeValue(p.app, kAXFocusedUIElementAttribute as String)
            #expect(CFEqual(focus as CFTypeRef, state == "A" ? p.tracksArea : p.b.element(800)))
        }
        #expect(!(try #require(json(AccessibilityChannel.defaultReleaseFocus(runtime: runtime(song())))["write_attempted"] as? Bool)))
    }

    // MARK: Parameters

    @Test(arguments: [
        ("select_region", ["track": .int(0)]), ("select_region", ["track": .int(0), "start_position": .string("5.1")]),
        ("set_region_mute", ["track": .int(0), "regions": .array([]), "muted": .bool(true)]),
        ("set_region_mute", ["track": .int(0), "regions": .array([.object(["bar": .int(1)])]), "muted": .bool(true)]),
        ("split_at", ["track": .int(0), "positions": .array([.string("5.1.1.1"), .string("5.1.1.1")])]),
        ("split_at", ["track": .int(0), "positions": .array([.int(5)])]),
    ] as [(String, [String: Value])])
    func wrongParametersNeverReachLogic(_ command: String, _ params: [String: Value]) async throws {
        let result = await EditDispatcher.handle(command: command, params: params, router: ChannelRouter(), cache: StateCache())
        #expect(try #require(result.isError))
        #expect(sharedToolText(result).contains("invalid_params"))
    }
}
