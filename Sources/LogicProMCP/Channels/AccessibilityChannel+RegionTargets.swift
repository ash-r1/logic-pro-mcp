import ApplicationServices
import Foundation

/// Regions named by the caller: select them, mute them, cut them at positions. Each target is proved to be
/// exactly one region before anything is written, and Logic's regions, read again, decide the answer.

/// A musical position as Logic counts it, every part from 1.
struct RegionPosition: Hashable, Comparable, Sendable, CustomStringConvertible {
    var parts: [Int]   // bar, beat, division, tick

    init(bar: Int, beat: Int = 1, division: Int = 1, tick: Int = 1) { parts = [bar, beat, division, tick] }

    /// "54.4.2.106", with the ranges `goto_position` takes.
    init?(_ text: String) {
        let read = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard read.count == 4, let bar = read[0], let beat = read[1], let division = read[2], let tick = read[3],
              TransportDispatcher.isValidPositionString(text) else { return nil }
        self.init(bar: bar, beat: beat, division: division, tick: tick)
    }

    static func < (a: Self, b: Self) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
    var description: String { parts.map(String.init).joined(separator: ".") }

    /// Where a region starts and ends, from Logic's help sentence. Logic leaves out the parts that are 1:
    /// "111 小節 176 ティック" is 111.1.1.176 (read on 13.0.1, ja). Nil when a part does not read as one of
    /// Logic's own units, so a position is never guessed. Chord names after the sentence are not looked at.
    static func span(in help: String) -> (start: Self, end: Self)? {
        for pattern in AXLocalePolicy.regionSpanPatterns() {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: help, range: NSRange(help.startIndex..., in: help)),
                  let first = Range(match.range(at: 1), in: help), let last = Range(match.range(at: 2), in: help),
                  let start = Self(words: help[first]), let end = Self(words: help[last]) else { continue }
            return (start, end)
        }
        return nil
    }

    /// "54 小節 4 拍 2 ディビジョン 106 ティック"
    private init?(words: Substring) {
        let beats = [AXLocalePolicy.beatSliderLabel, AXLocalePolicy.positionBeatsUnit]
        let divisions = [AXLocalePolicy.subdivisionSliderLabel, AXLocalePolicy.positionDivisionsUnit]
        let ticks = [AXLocalePolicy.tickSliderLabel, AXLocalePolicy.positionTicksUnit]
        var read = [1, 1, 1, 1], last = -1
        var rest = words[...]
        while let digit = rest.firstIndex(where: \.isNumber) {
            let number = rest[digit...].prefix(while: \.isNumber)
            let unit = rest[number.endIndex...].prefix { !$0.isNumber }.trimmingCharacters(in: .whitespaces)
            let index = last < 0 ? 0 : [beats, divisions, ticks].firstIndex { sets in
                sets.contains { set in set.labels.contains { unit.range(of: $0, options: [.anchored, .caseInsensitive]) != nil } }
            }.map { $0 + 1 }
            guard let index, index > last, let value = Int(number) else { return nil }
            read[index] = value
            last = index
            rest = rest[number.endIndex...]
        }
        guard last >= 0 else { return nil }
        parts = read
    }
}

/// How a caller names one region of a track.
struct RegionSelector: Codable, Sendable {
    var startBar: Int?
    var start: String?
    var name: String?

    enum CodingKeys: String, CodingKey { case startBar = "start_bar", start = "start_position", name }

    /// The name counts without Logic's words for a muted region, on both sides.
    func matches(_ region: RegionInfo) -> Bool {
        (startBar == nil || region.startBar == startBar) && (start == nil || region.start == start)
            && name.map { AXLocalePolicy.regionNameWithoutMute($0) == AXLocalePolicy.regionNameWithoutMute(region.name) } ?? true
    }

    var words: String {
        [startBar.map { "start_bar \($0)" }, start.map { "start_position \($0)" }, name.map { "name \"\($0)\"" }]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

/// Which commands Logic has Control-M assigned to. The table names commands by number only, so the chord is
/// posted while it is on exactly the commands of the preset Logic ships it with, and not once it was moved.
/// Apple: Control-M is "Mute Notes/Regions/Cells/Folders On/Off"
/// (docs/canon/web/logicpro-key-commands/main-window-tracks-and-various-editors.table.html).
enum RegionMuteKey {
    /// Read from the table of a Logic 13.0.1 (ja) with Apple's Japanese preset, 2026-12-30.
    static let commands: Set<String> = ["60", "634", "1630"]
    static let keyCode = LayoutKeyResolver.usKeyCodes["m"]!

    static func isAssigned(_ table: [String: Any]?, usesShippedKeys: Bool) -> Bool {
        guard let table else { return usesShippedKeys }
        return Set(table.filter { _, entry in
            guard let entry = entry as? [String: Any], entry["Modifier"] as? Int == 4 else { return false }
            switch entry["Flags"] as? Int {
            case 0: return [77, 109].contains(entry["Key"] as? Int)   // by the character it types
            case 1: return entry["Key"] as? Int == Int(keyCode)       // by its place on the keyboard
            default: return false
            }
        }.keys) == commands
    }

    static let production: @Sendable () -> Bool = {
        guard let id = LogicProTarget.runningApplication()?.bundleIdentifier else { return false }
        CFPreferencesAppSynchronize(id as CFString)
        func saved(_ key: String) -> CFPropertyList? { CFPreferencesCopyAppValue(key as CFString, id as CFString) }
        let table = saved("KeyCommands")
        if table != nil, table as? [String: Any] == nil { return false }
        return isAssigned(table as? [String: Any], usesShippedKeys: ArmKeyAssignment.usesShippedKeys(
            preset: saved("lastSelectedKeyCommandsPath") as? String, touched: saved("lastSelectedKeyCommandsTouched") as? Bool))
    }
}

extension AccessibilityChannel {
    typealias RegionEntry = (item: AXUIElement, info: RegionInfo)

    /// `extras` holds only plain JSON values, set once. Swift 6.1 cannot see that through `Any`.
    struct RegionRefusal: Error, @unchecked Sendable {
        let error: HonestContract.FailureError
        let hint: String
        var extras: [String: Any] = [:]

        func result(_ operation: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation) sent nothing: \(hint)",
                extras: ["operation": operation, "write_attempted": false].merging(more) { _, new in new }.merging(extras) { _, new in new }))
        }
    }

    /// Every region, in view or not; a refusal unless all of them read.
    private static func allRegions(_ runtime: AXLogicProElements.Runtime) -> Result<[RegionEntry], RegionRefusal> {
        guard case .success(let read) = enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true, keepingOutOfView: true),
              read.readsWholeTree else {
            return .failure(RegionRefusal(error: .readbackUnavailable, hint: "the regions could not be read completely. "
                + "A folded track stack hides its regions: expand it"))
        }
        return .success(read.regions)
    }

    static func regionFields(_ region: RegionInfo) -> [String: Any] {
        ["name": AXLocalePolicy.regionNameWithoutMute(region.name), "track": region.trackIndex, "start_bar": region.startBar,
         "start": region.start ?? NSNull(), "end": region.end ?? NSNull(), "muted": region.muted ?? NSNull()]
    }

    /// The one region of the track each selector names, bound to the track by the header it lies beside and
    /// not by the nearest one.
    private static func regions(
        named selectors: [RegionSelector], track: Int, in all: [RegionEntry], runtime: AXLogicProElements.Runtime
    ) -> Result<[RegionEntry], RegionRefusal> {
        func rows(_ element: AXUIElement) -> ClosedRange<CGFloat>? {
            guard let origin = AXHelpers.getPosition(element, runtime: runtime.ax), let size = AXHelpers.getSize(element, runtime: runtime.ax),
                  size.height > 0 else { return nil }
            return origin.y...(origin.y + size.height)
        }
        let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
        guard headers.indices.contains(track), let lane = rows(headers[track]) else {
            return .failure(RegionRefusal(error: .elementNotFound, hint: "track \(track) was not found in the Tracks area"))
        }
        let onTrack = all.filter { entry in
            guard entry.info.trackIndex == track, let own = rows(entry.item) else { return false }
            return lane.contains((own.lowerBound + own.upperBound) / 2)
        }
        var found: [RegionEntry] = []
        for selector in selectors {
            let hits = onTrack.filter { selector.matches($0.info) }
            guard hits.count == 1 else {
                return .failure(RegionRefusal(
                    error: hits.isEmpty ? .elementNotFound : .ambiguousTargetName,
                    hint: "\(hits.count) regions on track \(track) match \(selector.words)",
                    extras: ["regions_on_track": onTrack.map { regionFields($0.info) }]))
            }
            guard !found.contains(where: { CFEqual($0.item, hits[0].item) }) else {
                return .failure(RegionRefusal(error: .invalidParams, hint: "the same region is named twice (\(selector.words))"))
            }
            found.append(hits[0])
        }
        return .success(found)
    }

    /// Makes these the only selected regions and says whether a new read shows that. AXSelected toggles a
    /// region (measured), so only one that reads the wrong way is written.
    private static func selectOnly(_ wanted: [RegionEntry], _ runtime: AXLogicProElements.Runtime) async -> Bool {
        guard case .success(let all) = allRegions(runtime) else { return false }
        for entry in all {
            let want = wanted.contains { CFEqual($0.item, entry.item) }
            if regionSelectionFlag(entry.item, runtime: runtime.ax) == !want {
                _ = AXHelpers.setAttribute(entry.item, kAXSelectedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
            }
        }
        return await waitForEffect(1) { selected(runtime).map { now in
            now.count == wanted.count && now.allSatisfy { region in wanted.contains { CFEqual($0.item, region.item) } }
        } ?? false }
    }

    /// Nil unless every region and its selection read.
    private static func selected(_ runtime: AXLogicProElements.Runtime) -> [RegionEntry]? {
        guard case .success(let all) = allRegions(runtime) else { return nil }
        var selected: [RegionEntry] = []
        for entry in all {
            guard let flag = regionSelectionFlag(entry.item, runtime: runtime.ax) else { return nil }
            if flag { selected.append(entry) }
        }
        return selected
    }

    // MARK: Select

    static func defaultSelectRegion(
        track: Int, region: RegionSelector, runtime: AXLogicProElements.Runtime = .production
    ) async -> ChannelResult {
        let operation = "edit.select_region"
        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: operation, sendsNoKey: true) {
            return RegionRefusal(error: refusal.error, hint: refusal.hint, extras: refusal.extras).result(operation)
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else {
            return RegionRefusal(error: .unsupportedState, hint: "a dialog is open in Logic").result(operation)
        }
        let target: RegionEntry
        switch allRegions(runtime).flatMap({ regions(named: [region], track: track, in: $0, runtime: runtime) }) {
        case .failure(let refusal): return refusal.result(operation)
        case .success(let found): target = found[0]
        }
        guard OperationTraceContext.claimDeadlineEffect("select_region", rejectTaskCancellationWithoutContext: true) else {
            return RegionRefusal(error: .cancelled, hint: "the request ended before the selection").result(operation)
        }
        let landed = await selectOnly([target], runtime)
        let now = selected(runtime)
        let extras: [String: Any] = [
            "operation": operation, "write_attempted": true, "requested": regionFields(target.info),
            "selected": now.map { $0.map { regionFields($0.info) } } ?? NSNull(), "verify_source": "ax_selected",
        ]
        return .success(landed ? HonestContract.encodeStateA(extras: extras)
            : HonestContract.encodeStateB(reason: now == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
    }

    // MARK: Mute

    /// Logic offers no menu item for a region's mute, so Control-M is posted once, with exactly the regions
    /// that read the other way selected: the command toggles.
    static func defaultSetRegionMute(
        track: Int, selectors: [RegionSelector], muted: Bool,
        runtime: AXLogicProElements.Runtime = .production,
        processRuntime: ProcessUtils.Runtime = .production,
        keys: AXMouseHelper.Runtime = .production,
        keyIsAssigned: @Sendable () -> Bool = RegionMuteKey.production,
        seconds: Double = 3
    ) async -> ChannelResult {
        let operation = "edit.set_region_mute"
        let area: (window: AXUIElement, group: AXUIElement)
        switch await tracksAreaInFront(operation, runtime: runtime, processRuntime: processRuntime) {
        case .failure(let refusal): return refusal.result(operation)
        case .success(let found): area = found
        }
        let before: [RegionEntry], targets: [RegionEntry]
        switch allRegions(runtime).flatMap({ all in regions(named: selectors, track: track, in: all, runtime: runtime).map { (all, $0) } }) {
        case .failure(let refusal): return refusal.result(operation)
        case .success(let found): (before, targets) = found
        }
        // A muted track puts the same words on all its regions, so a region's own mute does not read there.
        guard let tracks = defaultGetTrackStates(runtime: runtime), tracks.indices.contains(track),
              tracks[track].isMuted == false, tracks.allSatisfy({ $0.isSoloed == false || $0.id == track }) else {
            return RegionRefusal(error: .unsupportedState, hint: "track \(track) is muted, another track is on solo, or that did not "
                + "read. A region's own mute cannot be told from the track's then: unmute the track and take the solo off").result(operation)
        }
        func fields(_ after: [RegionEntry]?) -> [String: Any] {
            ["operation": operation, "track": track, "muted": muted, "verify_source": "region_description",
             "regions": targets.map { target -> [String: Any] in
                 regionFields((after ?? before).first { CFEqual($0.item, target.item) }?.info ?? target.info)
             }]
        }
        let wrong = targets.filter { $0.info.muted != muted }
        guard !wrong.isEmpty else {
            return .success(HonestContract.encodeStateA(extras: fields(before).merging(["write_attempted": false, "changed": 0]) { _, new in new }))
        }
        guard keyIsAssigned() else {
            return RegionRefusal(error: .unsupportedState, hint: "Control-M is not, or not only, on the commands Logic ships it for, "
                + "so it was not posted. Choose a preset in Logic Pro > Key Commands, or mute the regions by hand").result(operation)
        }
        guard keys.canPost() else {
            return RegionRefusal(error: .postEventDenied, hint: "macOS does not let this process post keys").result(operation)
        }
        guard await selectOnly(wrong, runtime) else {
            return RegionRefusal(error: .selectionNotExclusive, hint: "the regions could not be made the only selected ones. No key was posted")
                .result(operation, ["selection_changed": true])
        }
        enum Attempt { case stopped(String), posted(Bool) }
        let outcome = keys.inputSource.withKeyCommandLayout(
            keyCode: RegionMuteKey.keyCode, flags: .maskControl, includeControlChords: true,
            settleAfter: { if case .posted(true) = $0 { true } else { false } }, { () -> Attempt in
                guard processRuntime.logicIsFrontmost() else { return .stopped("Logic is not in front") }
                guard tracksAreaHasFocus(area.group, runtime), syntheticKeyFocusRefusal(runtime: runtime) == nil else {
                    return .stopped("the focus left the Tracks area")
                }
                guard OperationTraceContext.claimDeadlineEffect("region_mute", rejectTaskCancellationWithoutContext: true) else {
                    return .stopped("the request ended")
                }
                return .posted(keys.postFlaggedKeyEvent(RegionMuteKey.keyCode, .maskControl))
            })
        var stopped: String?
        switch outcome {
        case .refused(let why):
            stopped = "the keyboard layout could not be set to one that types M (\(why.failure ?? "input_source_unreadable"))"
        case .posted(.stopped(let why), _): stopped = why
        case .posted(.posted(let sent), _): if !sent { stopped = "macOS did not take the key" }
        }
        if let stopped {
            return RegionRefusal(error: .unsupportedState, hint: "\(stopped). No key was posted").result(operation, ["selection_changed": true])
        }
        // Everything as before, but for the mute of the regions that were to change.
        func scene(_ all: [RegionEntry], changing: [RegionEntry] = []) -> [String] {
            all.map { entry in
                let flag = changing.contains { CFEqual($0.item, entry.item) } ? muted : entry.info.muted == true
                return "\(entry.info.trackIndex)|\(flag)|\(AXLocalePolicy.regionNameWithoutMute(entry.info.name))|\(entry.info.rawHelp ?? "")"
            }.sorted()
        }
        let expected = scene(before, changing: wrong)
        var after: [RegionEntry]?
        let landed = await waitForEffect(seconds) {
            after = try? allRegions(runtime).get()
            return after.map { scene($0) == expected } ?? false
        }
        let extras = fields(after).merging(["write_attempted": true, "via": "key_command", "changed": wrong.count]) { _, new in new }
        if landed { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(
            reason: after == nil ? .readbackUnavailable : .readbackMismatch, extras: extras.merging(["safe_to_retry": false]) { _, new in new }))
    }

    // MARK: Split

    /// Cuts one track at every position, left to right. All positions are checked before the first cut; a
    /// position where a region already ends and the next begins counts as done, so a stopped request can be
    /// sent again. Each cut is proved to the tick by the two regions that meet there.
    static func defaultSplitAt(
        track: Int, positions: [RegionPosition],
        runtime: AXLogicProElements.Runtime = .production,
        processRuntime: ProcessUtils.Runtime = .production,
        playhead injected: RegionPlayhead? = nil,
        seconds: Double = 3
    ) async -> ChannelResult {
        let operation = "edit.split_at"
        let playhead = injected ?? .live(runtime)
        if case .failure(let refusal) = await tracksAreaInFront(operation, runtime: runtime, processRuntime: processRuntime) {
            return refusal.result(operation)
        }
        enum Place { case inside(RegionEntry), boundary }
        func place(_ position: RegionPosition) -> Result<Place, RegionRefusal> {
            allRegions(runtime).flatMap { all in
                let there = all.filter { $0.info.trackIndex == track }
                var inside: [RegionEntry] = [], ends = false, starts = false
                for entry in there {
                    guard let span = RegionPosition.span(in: entry.info.rawHelp ?? "") else {
                        return .failure(RegionRefusal(error: .readbackUnavailable, hint: "the exact start and end of \"\(entry.info.name)\" did not read"))
                    }
                    if span.start < position, position < span.end { inside.append(entry) }
                    if span.end == position { ends = true }
                    if span.start == position { starts = true }
                }
                if inside.isEmpty, ends, starts { return .success(.boundary) }
                guard inside.count == 1 else {
                    return .failure(RegionRefusal(error: inside.isEmpty ? .elementNotFound : .ambiguousTargetName,
                        hint: "\(inside.count) regions on track \(track) contain \(position)",
                        extras: ["position": position.description, "regions_on_track": there.map { regionFields($0.info) }]))
                }
                // The lane is proved the way every named region is.
                return regions(named: [RegionSelector(startBar: nil, start: inside[0].info.start, name: inside[0].info.name)],
                               track: track, in: all, runtime: runtime).map { .inside($0[0]) }
            }
        }
        var todo: [RegionPosition] = [], done: [RegionPosition] = []
        for position in positions.sorted() {
            switch place(position) {
            case .failure(let refusal): return refusal.result(operation)
            case .success(.boundary): done.append(position)
            case .success(.inside): todo.append(position)
            }
        }
        let already = done.map(\.description)
        guard playhead.position() != nil else {
            return RegionRefusal(error: .unsupportedState, hint: "regions are cut only while the transport is stopped").result(operation)
        }
        var cut: [String] = [], last: Any = NSNull()
        func extras(_ more: [String: Any] = [:]) -> [String: Any] {
            ["operation": operation, "track": track, "cut": cut, "already_cut": already,
             "remaining": todo.map(\.description).filter { !cut.contains($0) }, "selected_right": last,
             "write_attempted": !cut.isEmpty, "verify_source": "arrange_regions"].merging(more) { _, new in new }
        }
        func stopped(_ position: RegionPosition, _ why: String, attempted: Bool, _ detail: Any = NSNull()) -> ChannelResult {
            let fields = extras(["stopped_at": position.description, "note": why, "detail": detail,
                                 "write_attempted": attempted || !cut.isEmpty, "safe_to_retry": !attempted])
            if attempted || !cut.isEmpty { return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: fields)) }
            return .error(HonestContract.encodeStateC(error: .unsupportedState, hint: "\(operation) cut nothing: \(why)", extras: fields))
        }
        for position in todo {
            guard !Task.isCancelled else { return stopped(position, "the request ended", attempted: false) }
            let asked = position.description
            var shown: String?
            let moved = await playhead.move(asked)
            let arrived = moved ? await waitForEffect(1) {
                shown = playhead.position()
                return shown.map { asked == $0 || asked.hasPrefix($0 + ".") } ?? false
            } : false
            guard arrived else { return stopped(position, "the playhead did not reach the position", attempted: false, shown ?? NSNull()) }
            let target: RegionEntry
            switch place(position) {
            case .success(.inside(let entry)): target = entry
            case .success(.boundary): return stopped(position, "the regions changed during the request", attempted: false)
            case .failure(let refusal): return stopped(position, refusal.hint, attempted: false)
            }
            let answer = await runRegionEdit(.split, selecting: { await selectOnly([target], runtime) },
                                             runtime: runtime, processRuntime: processRuntime, seconds: seconds)
            let body = decodedJSONObject(answer.message)
            let attempted = body?["write_attempted"] as? Bool ?? true
            guard channelResultIsVerified(answer), case .success(.boundary) = place(position) else {
                return stopped(position, attempted ? "the cut did not read back at the position" : "the cut was not sent",
                               attempted: attempted, body ?? NSNull())
            }
            cut.append(asked)
            last = body?["selected_right"] ?? NSNull()
        }
        return .success(HonestContract.encodeStateA(extras: extras()))
    }

    /// After a cut Logic can leave nothing selected. The part behind each cut is selected, and both are named.
    static func selectRightParts(
        before: RegionScene, after: RegionScene, runtime: AXLogicProElements.Runtime
    ) async -> [String: Any] {
        guard case .success(let all) = allRegions(runtime) else { return ["right_part_selected": false] }
        let gone = RegionScene.subtract(after.regions, from: before.regions).compactMap { old in
            RegionPosition.span(in: old.help).map { (track: old.track, span: $0) }
        }
        let new = RegionScene.subtract(before.regions, from: after.regions)
        let parts = all.filter { entry in
            new.contains(RegionScene.Region(track: entry.info.trackIndex, name: entry.info.name, help: entry.info.rawHelp ?? ""))
        }
        let right = parts.filter { entry in
            guard let own = RegionPosition.span(in: entry.info.rawHelp ?? "") else { return false }
            return gone.contains { $0.track == entry.info.trackIndex && $0.span.end == own.end && $0.span.start < own.start }
        }
        let landed = right.count == gone.count && !right.isEmpty ? await selectOnly(right, runtime) : false
        return ["split_into": parts.map { regionFields($0.info) }, "selected_right": right.map { regionFields($0.info) },
                "right_part_selected": landed]
    }

    // MARK: Playhead

    /// The stopped playhead to the tick. A control bar that shows less is switched to Beats for the reading and
    /// back after it; no position moves.
    static func readFullPosition(
        runtime: AXLogicProElements.Runtime = .production,
        position: (() -> String?)? = nil,
        selectBeats: (() -> ControlBarDisplayMode.Switch)? = nil,
        restore: ((ControlBarDisplayMode.Lease) -> ControlBarDisplayMode.Restore)? = nil
    ) async -> ChannelResult {
        let operation = "transport.read_full_position"
        let read = position ?? RegionPlayhead.live(runtime).position
        func full() -> String? { read().flatMap { $0.split(separator: ".").count == 4 ? $0 : nil } }
        func answer(_ value: String, restored: Bool?) -> ChannelResult {
            .success(HonestContract.encodeStateA(extras: ["operation": operation, "position": value,
                                                          "display_mode_restored": restored as Any? ?? NSNull()]))
        }
        guard read() != nil else {
            return RegionRefusal(error: .unsupportedState, hint: "the position reads only while the transport is stopped").result(operation)
        }
        if let value = full() { return answer(value, restored: nil) }
        switch selectBeats?() ?? ControlBarDisplayMode.selectBeats(runtime: runtime) {
        case .unavailable(let why):
            return RegionRefusal(error: .readbackUnavailable, hint: "the control bar shows only a part of the position, and its display "
                + "could not be switched to Beats: \(why)").result(operation)
        case .unsettled(let lease, let why):
            let back = lease.map { restore?($0) ?? ControlBarDisplayMode.restore($0, runtime: runtime) } == .restored
            return RegionRefusal(error: .readbackUnavailable, hint: "switching the control bar's display did not settle: \(why)")
                .result(operation, ["display_mode_restored": back])
        case .switched(let lease):
            var value: String?
            _ = await waitForEffect(ControlBarDisplayMode.positionComponentsTimeout) { value = full(); return value != nil }
            let back = (restore?(lease) ?? ControlBarDisplayMode.restore(lease, runtime: runtime)) == .restored
            guard let value else {
                return RegionRefusal(error: .readbackUnavailable, hint: "the division and the tick did not read")
                    .result(operation, ["display_mode_restored": back])
            }
            return answer(value, restored: back)
        }
    }

    // MARK: Focus

    /// Takes the focus out of a text field that holds no pending text, and out of nothing else.
    /// Unchanged is proved, not assumed: an empty search field, or a name field whose value is the name the
    /// element above it still carries. Leaving a field commits it, and then to what it already was.
    static func defaultReleaseFocus(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        let operation = "edit.release_focus"
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else {
            return RegionRefusal(error: .unsupportedState, hint: "a dialog is open in Logic").result(operation)
        }
        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: operation, sendsNoKey: true) {
            guard case .textEditing(let role, _) = readLogicKeyboardFocus(runtime: runtime) else {
                return RegionRefusal(error: refusal.error, hint: refusal.hint, extras: refusal.extras).result(operation)
            }
            if leaveUnchangedNameField(runtime: runtime) {
                return .success(HonestContract.encodeStateA(extras: ["operation": operation, "write_attempted": true, "released": role]))
            }
            guard focusedFieldIsUnchanged(runtime) else {
                return RegionRefusal(error: .unsafeFocusForSyntheticKey, hint: "the focused text field (\(role)) may hold text that is not "
                    + "entered yet. Press Return or Escape in Logic", extras: ["focus_guard": role]).result(operation)
            }
            guard focusTracksArea(runtime) != nil, readLogicKeyboardFocus(runtime: runtime).readsAsNoEditor else {
                return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: ["operation": operation, "write_attempted": true]))
            }
            return .success(HonestContract.encodeStateA(extras: ["operation": operation, "write_attempted": true, "released": role]))
        }
        return .success(HonestContract.encodeStateA(extras: ["operation": operation, "write_attempted": false, "released": NSNull()]))
    }

    private static func focusedFieldIsUnchanged(_ runtime: AXLogicProElements.Runtime) -> Bool {
        let ax = runtime.ax
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let field: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: ax),
              AXHelpers.getRole(field, runtime: ax) == kAXTextFieldRole as String,
              let value = AXHelpers.getValue(field, runtime: ax) as? String else { return false }
        if value.isEmpty {
            return AXHelpers.getAttribute(field, kAXSubroleAttribute as String, runtime: ax) == kAXSearchFieldSubrole as String
        }
        let above: AXUIElement? = AXHelpers.getAttribute(field, kAXParentAttribute, runtime: ax)
        guard let above, [kAXTextFieldRole as String, kAXLayoutItemRole as String].contains(AXHelpers.getRole(above, runtime: ax) ?? ""),
              let name = AXHelpers.getDescription(above, runtime: ax) else { return false }
        return [name, AXLocalePolicy.regionNameWithoutMute(name)].contains {
            $0.precomposedStringWithCanonicalMapping == value.precomposedStringWithCanonicalMapping
        }
    }
}
