import CoreImage
import Diagnostics
import GameCore
import GameDetection
import GameStore
import InputKit
import RuntimeCore
import SwiftUI
import UIKit

extension PlayerScreen {
    /// The game's picture while paused: a native engine's frozen frame, the web view's own snapshot, or failing
    /// both the host view as drawn.
    func capture() async -> CGImage? {
        var image = host.frozenFrameView.isHidden ? nil : host.frozenFrameView.image?.cgImage
        if image == nil {
            image = await model.coordinator?.captureScreen()
        }
        if image == nil, let view = host.view {
            let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
            image = renderer.image { _ in _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: false) }.cgImage
        }
        return image
    }

    func screenshot() async -> String {
        guard let image = await capture() else { return "This game's picture could not be captured." }
        let result = await Screenshot.save(image)
        OPLog.log(.ui, .info, "screenshot \(image.width)x\(image.height): \(result)")
        return result
    }

    /// This engine's own pad: the RPG Maker keys for RPG Maker (XP confirming with Enter), the general keys otherwise.
    var builtInControls: ControlsLayoutSet {
        .defaults(rpgMaker: padFamily != "keyboard", xp: padFamily == "rpgMakerXP")
    }

    /// Games whose pads share keys, and so can share a layout: "rpgMakerXP", "rpgMaker" or "keyboard".
    var padFamily: String {
        let engine = snapshot.report.descriptor.engine
        let rpgMaker: Set<EngineFamily> = [.rpgMakerVX, .rpgMakerVXAce, .rpgMakerMV, .rpgMakerMZ, .rpgMaker2000, .rpgMaker2003]
        return engine == .rpgMakerXP ? "rpgMakerXP" : rpgMaker.contains(engine) ? "rpgMaker" : "keyboard"
    }

    /// The controller icon: hold the game still and open the editor over it; Done or Cancel resumes.
    func editControls() async {
        guard !overlay.paused, !leaving else { return }
        overlay.paused = true
        await model.pause()
        overlay.editing = true
        withAnimation(Theme.motion(Theme.sheet, reduce: reduceMotion)) { editingControls = true }
    }

    func closeMenu() {
        withTransaction(\.disablesAnimations, true) { menuShown = false }
    }

    func finishEditing() {
        editingControls = false
        overlay.editing = false
        Task { await resume() }
    }

    func start() async {
        // A fallback retry must not start behind a screen the player already left.
        guard !leaving else { return }
        // Only the drawn controls accept touches; the rest of the hosted layer passes through to the game.
        startedAt = .now
        hung = false
        model.runtimeFailure = nil
        overlay.layouts = model.controlsLayouts(for: game.id, family: padFamily) ?? builtInControls
        overlay.padKey = "omniplay.controls.visible.\(game.id)"
        if model.profileValue("mouseMode", for: game.id).flatMap(MouseMode.init(rawValue:)) == .touchpad {
            overlay.touchpadSpeed = model.profileValue("mouseSpeed", for: game.id).flatMap(Double.init) ?? 1
        }
        // Every engine gets the overlay: engines that read the screen themselves show only its eye.
        if controls == nil {
            installControls()
        }
        if notesHost == nil {
            installNotes()
        }
        notes.onLeave = { Task { await leave() } }
        NativeWatchdog.onFirstFrame = { firstPicture() }
        host.onPauseRequested = { Task { await pause() } }
        host.onPauseFrame = { overlay.pauseFrame = $0 }
        host.onEvent = { event in handle(event) }
        // A crash on one of the engine's own threads stops that thread, not the app; the game has to end with it.
        CrashGuard.onThreadCrash = { status in handle(.ended(status: status)) }
        if capture == nil {
            startCapture()
        }
        await launch()
    }

    /// Engine events that concern the screen: hints to remember, the engine ending, launch timing.
    func handle(_ event: RuntimeEvent) {
        switch event {
        case let .profileHint(key, value):
            model.remember(hint: key, value: value, for: game.id)
        case let .ended(status):
            let category = crashCategory
            // An engine that reported an error before ending says why; a clean end with nothing said is the game's Quit.
            if let crash = CrashGuard.describe(status: status) {
                model.runtimeFailure = nil
                fail(crash, category: CrashGuard.statusBase - status == SIGEMT ? .hang : category)
            } else if let message = model.runtimeFailure {
                model.runtimeFailure = nil
                fail(message, category: category)
            } else if status == 0 {
                Task { await leave() }
            } else {
                fail("The game stopped with an error (status \(status)). The session log has the details.", category: category)
            }
        case let .watchdogStalled(seconds) where seconds >= NativeWatchdog.hangLimit:
            hung = true
        case let .gradeReached(grade):
            // UX-PERF-001: Play to the engine's first picture (the web runtime: RPG Maker's scene loop running).
            OPLog.log(.ui, .info, "launch timing: \(grade) after \(Self.ms(since: startedAt)) ms")
            introReached = true
            // RGSS, EasyRPG and ScummVM open their window before the game draws: the watchdog says when it does.
            guard !NativeWatchdog.awaitingFirstFrame else { return }
            guard notes.loaded != nil else { notes.settled = true; return }
            settleSoon()
            // A game that streams its files as it plays never goes quiet; the note is for the start only.
            Task {
                try? await Task.sleep(for: .seconds(8))
                notes.settled = true
            }
        case let .loading(files, bytes) where !notes.settled:
            notes.loaded = (files, bytes)
            settleSoon()
        case let .log(.javascript, line) where !notes.settled && line.hasPrefix("[error] "):
            notes.pageError = "The game reported: " + line.dropFirst(8)
        case let .fastForwardChanged(multiplier):
            overlay.fastForward = multiplier
        default:
            break
        }
    }

    /// The loading note goes once the game has drawn and then asked for no file for two seconds.
    func settleSoon() {
        settleTask?.cancel()
        settleTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, introReached else { return }
            notes.settled = true
        }
    }

    /// Controllers: buttons go through the input bus; Options opens OmniPlay's menu.
    func startCapture() {
        let bus = InputBus()
        bus.onEvent = { model.send($0) }
        let capture = ControllerCapture(bus: bus, mapping: model.controllerMapping(for: game.id))
        // Options opens OmniPlay's menu; the mapping screen, while open, takes buttons for itself.
        capture.onButton = { button, down in
            if let listener = model.controllerListener {
                if down {
                    listener(button)
                }
                return true
            }
            if button == .options {
                if down {
                    Task { await pause() }
                }
                return true
            }
            return false
        }
        model.activeCapture = capture
        capture.onControllerCountChanged = { count in
            overlay.controllers = count
            OPLog.log(.ui, .info, "controllers connected: \(count)")
        }
        capture.start()
        OPLog.log(
            .ui,
            .info,
            """
            touch controls visible=\(overlay.padVisible) layout=\(overlay.layouts?.source ?? "built-in") \
            opacity=\(overlay.layouts?.opacity ?? controlsOpacity) controllers=\(overlay.controllers)
            """
        )
        self.capture = capture
    }

    /// Starts the runtime, with the "Starting…" note when that takes over a second; it stays until the first picture.
    func launch() async {
        introReached = false
        overlay.fastForward = 1
        notes.restart(runtime: model.pendingFallback[game.id] ?? snapshot.resolution.selectedRuntime, firstStart: game.lastPlayedAt == nil)
        let startingNote = Task {
            try await Task.sleep(for: .seconds(1))
            notes.shown = true
        }
        // A launch that fails or is left takes the note down; one that starts keeps it until the first picture.
        var started = false
        defer {
            if !started {
                startingNote.cancel()
                notes.settled = true
            }
        }
        do {
            _ = try await model.play(game, snapshot: snapshot, host: host)
            started = true
            // Paused while preparing or starting: the coordinator could not pause then, so it is paused now, before
            // a native engine's window covers the menu.
            if overlay.paused {
                await model.pause()
            }
            OPLog.log(.ui, .info, "launch timing: runtime started after \(Self.ms(since: startedAt)) ms")
            if let line = model.launchNotice {
                flash(line, seconds: 6)
            }
            #if DEBUG
                if let delay = DebugLaunch.probeStateDelay {
                    Task {
                        try? await Task.sleep(for: .seconds(delay))
                        await model.probeState()
                    }
                }
                if DebugLaunch.openPauseMenu {
                    try? await Task.sleep(for: .seconds(2))
                    await pause()
                }
            #endif
            overlay.speed = await model.coordinator?.speedChoices
            overlay.engineMenu = await model.coordinator?.engineMenuTitle
            // A retry on a sibling runtime that plays through the boot window becomes this game's runtime.
            if model.pendingFallback[game.id] != nil {
                Task {
                    try? await Task.sleep(for: FallbackPolicy.bootWindow)
                    if failure == nil, !leaving, model.playing?.id == game.id {
                        await model.fallbackSucceeded(for: game.id)
                    }
                }
            }
        } catch let error as CoordinatorError {
            fail(Self.describe(error), category: .engineRefusedContent)
        } catch is CancellationError {
            // Left while media was being prepared; the screen is already on its way out.
        } catch {
            fail(error.localizedDescription, category: .engineRefusedContent)
        }
    }

    /// How an engine's end or error is classed: a hang, else a crash at boot or in play by the time since start.
    var crashCategory: FailureCategory {
        if hung {
            return .hang
        }
        return (!introReached || ContinuousClock.now - startedAt <= FallbackPolicy.bootWindow) ? .crashAtBoot : .crashInPlay
    }

    /// A failure at boot gets one retry on a sibling runtime (`FallbackPolicy`); anything else, or a second failure,
    /// is shown to the player.
    func fail(_ message: String, category: FailureCategory) {
        guard !failing else { return }
        failing = true
        Task {
            let elapsed = ContinuousClock.now - startedAt
            if !leaving, category.mayFallBack, (!introReached || elapsed <= FallbackPolicy.bootWindow) {
                // Stopped first: the stop spends the engine's slots, and the candidate must see which are left.
                await model.stopPlaying(reason: .crash(detail: message))
                guard !leaving else { return }
                if let runtime = await model.fallbackCandidate(
                    for: game,
                    snapshot: snapshot,
                    failure: category,
                    elapsed: elapsed,
                    introReached: introReached
                ) {
                    // Flashed, not set: a retry that plays must not keep the line over the game.
                    flash("Trying a compatible runtime (\(DetectionExplainer.name(runtime)))…", seconds: 8)
                    failing = false
                    await start()
                    return
                }
            }
            model.fallbackFailed(for: game.id)
            notes.notice = nil
            notes.settled = true
            // A hung engine's own window stays key above the app's and would hide the alert.
            if host.engineWindow?.isHidden == false {
                host.showFrozenFrame(nil)
            }
            failure = message
            overlay.failed = true
        }
    }

    /// The touch controls live inside the runtime host's overlay, not in a SwiftUI overlay on this screen.
    /// The overlay follows the picture: a native engine opens its own `UIWindow` above the app's, and anything
    /// left in the SwiftUI layer ends up behind it — visible in a screenshot only because the engine's window
    /// is what you are actually looking at.
    func installControls() {
        let surface = ControlsPassthroughView()
        let controller = UIHostingController(rootView: OverlayControls(
            overlay: overlay,
            onHitRegions: { [weak surface] regions in surface?.regions = regions },
            onEditControls: { Task { await editControls() } },
            onFastForward: { setFastForward($0) },
            send: { model.send($0) }
        ))
        hostInOverlay(controller, surface: surface, at: 0)
        controls = controller
        controlsSurface = surface
    }

    func removeControls() {
        controls?.willMove(toParent: nil)
        controls?.view.removeFromSuperview()
        controls?.removeFromParent()
        controlsSurface?.removeFromSuperview()
        controls = nil
        controlsSurface = nil
    }

    func pause() async {
        guard !overlay.paused, !leaving else { return }
        // Removing the input views releases any held key, modifier or mouse button before resuming later.
        overlay.paused = true
        let start = ContinuousClock.now
        // Hide the native engine window right away so PauseMenu appears immediately even on a slow-pausing engine.
        if host.engineWindow?.isHidden == false {
            host.showFrozenFrame(nil)
        }
        withTransaction(\.disablesAnimations, true) { menuShown = true }
        await model.pause()
        // Left while the engine was pausing: no menu or frozen frame over a screen that is going away.
        guard !leaving, menuShown else { return }
        let engine = Self.ms(since: start)
        let frame = host.frozenFrameView.isHidden
            ? await model.coordinator?.captureScreen(width: 480 / (host.view.window?.screen.scale ?? 3))
            : host.frozenFrameView.image?.cgImage
        let captured = Self.ms(since: start)
        let backdrop = await Task.detached { PauseBackdrop.make(frame) }.value
        guard !leaving, menuShown else { return }
        pausedFrame = backdrop
        OPLog.log(.ui, .debug, "pause timing: engine \(engine) ms, frame \(captured) ms, backdrop \(Self.ms(since: start)) ms")
    }

    static func ms(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    /// Shows a line over the game for a while, then clears it.
    func flash(_ line: String, seconds: Int) {
        notes.notice = line
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if notes.notice == line {
                notes.notice = nil
            }
        }
    }

    static func played(since start: ContinuousClock.Instant) -> String {
        let minutes = Int((ContinuousClock.now - start).components.seconds / 60)
        return minutes < 1 ? "just started" : "\(minutes) min played"
    }

    func resume() async {
        guard !leaving else { return }
        pausedFrame = nil
        await model.resume()
        if !host.frozenFrameView.isHidden {
            host.hideFrozenFrame()
        }
        overlay.paused = false
    }

    func leave() async {
        guard !leaving else { return }
        leaving = true
        // A fallback that has not played through the boot window is not kept, and must not linger for a later launch.
        model.pendingFallback[game.id] = nil
        model.cancelMediaPreparation()
        closeMenu()
        capture?.stop()
        CrashGuard.onThreadCrash = nil
        NativeWatchdog.onFirstFrame = nil
        notes.settled = true
        removeControls()
        await model.stopPlaying()
        if let warning = model.saveWarning {
            failure = warning
            model.saveWarning = nil
        } else {
            dismiss()
        }
    }

    static func describe(_ error: CoordinatorError) -> String {
        switch error {
        case .busy: "Another game is still closing. Try again in a moment."
        case let .preflight(p):
            switch p {
            case .ok: "Ready."
            case .slotBusy: "Another game is running."
            case .slotSpent:
                "This engine runs one game per app launch. Use Save & Relaunch on the game's page, or close OmniPlay and open it again."
            case let .notBuilt(r): "The \(DetectionExplainer.name(r)) runtime is not part of this build."
            case let .noRuntime(reason): reason
            }
        case let .prepareFailed(d): "Preparing the game failed: \(d)"
        case let .startFailed(d): "Starting the game failed: \(d)"
        }
    }
}
