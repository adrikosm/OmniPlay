#if canImport(UIKit)
    import Diagnostics
    import Foundation
    import GameCore
    import InputKit
    import OverlayVFS
    import RuntimeCore
    import SaveKit
    import UIKit

    /// Imported Godot 4 games (their exported `.pck`) through the embedded Godot engine.
    ///
    /// Godot runs the pack with `--main-pack`; `user://`, where Godot games keep saves and settings, is the game's
    /// `Saves/slots` (stock iOS Godot would use Documents). Godot's view controller sits in a window of its own that the
    /// host places in its scene. Godot reads touches, controllers and keyboards itself, so host input is ignored. One
    /// game per process: every stop is `.slotSpent`.
    @MainActor
    public final class GodotRuntime: GameRuntime {
        public enum Failure: Error, CustomStringConvertible {
            case notPrepared
            case engineMissing
            case packMissing
            case noFrames

            public var description: String {
                switch self {
                case .notPrepared: "The session was not prepared."
                case .engineMissing: "This build has no Godot engine."
                case .packMissing: "The game's .pck file is missing."
                case .noFrames: "Godot did not draw the game; see the session log."
                }
            }
        }

        private let bucket: GodotBucket
        private var configuration: RuntimeConfiguration?
        private var library: GodotEngineLibrary?
        private var arguments: [String] = []
        private weak var host: (any RuntimeHost)?
        private var window: UIWindow?
        private var observers: [NSObjectProtocol] = []
        /// True while `pumpUnderCrashGuard` turns the run loop for Godot.
        private var pumping = false
        /// `stop` is under way: the engine's end is expected.
        private var stopping = false
        private var crashed = false
        private var backgroundTask = UIBackgroundTaskIdentifier.invalid

        public init(bucket: GodotBucket) {
            self.bucket = bucket
        }

        public func prepare(configuration: RuntimeConfiguration) async throws {
            guard let library = GodotEngineLibrary.bundled(.init(bucket: bucket)) else { throw Failure.engineMissing }
            guard library.isAvailable else { throw GodotEngineLibrary.Failure.alreadySpent }
            self.configuration = configuration
            self.library = library
            let game = configuration.originalRoot
            guard let entry = configuration.entryPoint,
                  FileManager.default.fileExists(atPath: game.appending(path: entry).path(percentEncoded: false))
            else { throw Failure.packMissing }
            try configuration.ensureSessionDirectories()

            arguments = [
                "--main-pack", game.appending(path: entry).path(percentEncoded: false),
            ]
            // Godot 3 has no --log-file.
            if bucket != .v36 {
                arguments += ["--log-file", configuration.logDirectory.appending(path: "godot.log").path(percentEncoded: false)]
            }
            // Godot 4's simulator build has only its OpenGL ES 3 (compatibility) renderer: Godot's Metal driver refuses
            // the simulator's GPU. On the phone Metal is the default unless the player chose Compatibility.
            #if targetEnvironment(simulator)
                let opengl = true
            #else
                let opengl = configuration.profile.overrides["renderer"] == "opengl3"
            #endif
            if bucket != .v36 {
                arguments += ["--rendering-driver", opengl ? "opengl3" : "metal"]
            }
            if ProcessInfo.processInfo.environment["OMNIPLAY_MUTE"] != nil {
                arguments += ["--audio-driver", "Dummy"]
            }
            OPLog.log(.runtime, .info, "godot \(bucket.rawValue) for \(entry)", session: configuration.sessionID)
        }

        public func start(in host: any RuntimeHost) async throws {
            guard let configuration, let library else { throw Failure.notPrepared }
            self.host = host
            let cache = configuration.cacheDirectory.appending(path: "godot", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            Self.teachDelegateWindow(host.containerView.window)
            try library.setup(arguments: arguments, userDirectory: configuration.saveDirectory, cacheDirectory: cache)
            guard let raw = library.surface() else { throw Failure.notPrepared }
            // Godot in its own window, like the other native engines' windows.
            let window: UIWindow
            if library.engine != .godot3 {
                guard let scene = host.containerView.window?.windowScene else { throw Failure.notPrepared }
                window = UIWindow(windowScene: scene)
                window.rootViewController = Unmanaged<UIViewController>.fromOpaque(raw).takeUnretainedValue()
            } else {
                window = Unmanaged<UIWindow>.fromOpaque(raw).takeUnretainedValue()
                window.windowScene = host.containerView.window?.windowScene
            }
            window.makeKeyAndVisible()
            self.window = window
            host.adoptEngineWindow(window)
            pumpUnderCrashGuard(name: library.engine.framework)

            // Start-up (setup2, the main scene, and cold Metal shader compilation) happens over Godot's first frames.
            let deadline = ContinuousClock.now + .seconds(90)
            while library.frames < 3, ContinuousClock.now < deadline {
                if library.status == .stopped || library.status == .failed {
                    throw Failure.noFrames
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard library.frames >= 3 else { throw Failure.noFrames }
            // Godot's view controller answers with the project's handheld orientation once set up. The host holds it,
            // because the scene asks the app, not Godot, while Godot's window is hidden behind the pause menu; left to
            // follow the device the game came back portrait from Home (Godot 4) or turned with the phone (Godot 3).
            let mask = window.rootViewController?.supportedInterfaceOrientations ?? .all
            let orientation: OrientationPreference =
                mask.isSubset(of: .landscape) ? .landscape : mask.isSubset(of: [.portrait, .portraitUpsideDown]) ? .portrait : .any
            // Godot's "landscape" (its default) answers one side only, and Godot's window is key, so the scene would
            // not follow the phone to the other side. A landscape game answers both, like "sensor_landscape".
            if orientation == .landscape, let controller = window.rootViewController {
                let both: @convention(block) (AnyObject) -> UInt = { _ in UIInterfaceOrientationMask.landscape.rawValue }
                let selector = #selector(getter: UIViewController.supportedInterfaceOrientations)
                class_replaceMethod(type(of: controller), selector, imp_implementationWithBlock(both), "Q@:")
            }
            host.lockOrientation(orientation)
            observeLifecycle()
            host.runtimeDidEmit(.gradeReached(.intro))
            OPLog.log(.runtime, .info, "godot drawing, \(orientation)", session: configuration.sessionID)
        }

        /// Godot draws from display-link callbacks on the main run loop, not from a main loop of its own. Turning that
        /// run loop here, inside `EngineMainThread`, puts those callbacks under the crash guard like the other native
        /// engines' loops: a crash or hang in Godot ends the session, not the app.
        private func pumpUnderCrashGuard(name: String) {
            pumping = true
            EngineMainThread.run(name) { [self] in
                while MainActor.assumeIsolated({ pumping }) {
                    let st = MainActor.assumeIsolated { library?.status }
                    if st == .stopped || st == .failed {
                        return st == .failed ? 1 : 0
                    }
                    CFRunLoopRunInMode(.defaultMode, 0.25, false)
                }
                return 0
            } exited: { [weak self] status in
                guard let self else { return }
                let wasPumping = pumping
                pumping = false
                crashed = status != 0
                if !stopping, status != 0 || wasPumping {
                    host?.runtimeDidEmit(.ended(status: status))
                }
            }
        }

        /// Godot 3 and 4 read `UIApplication.shared.delegate.window` on every frame once the device's motion sensors
        /// are on, which is always on a phone. The app's delegate answers it; should the delegate UIKit actually holds
        /// (SwiftUI's own, which forwards to the app's) not, it is taught to here, since an unanswered selector is an
        /// exception that ends the whole app, not just the game.
        private static func teachDelegateWindow(_ window: UIWindow?) {
            guard let delegate = UIApplication.shared.delegate as? NSObject else { return }
            let selector = NSSelectorFromString("window")
            guard !delegate.responds(to: selector) else { return }
            weak var fallback = window
            let answer: @convention(block) (AnyObject) -> UIWindow? = { _ in fallback }
            class_addMethod(type(of: delegate), selector, imp_implementationWithBlock(answer), "@@:")
            OPLog.log(.runtime, .info, "app delegate taught to answer window for Godot")
        }

        private func observeLifecycle() {
            observers = EngineAppEvents.observe(memoryWarning: true) { [weak self] event in
                self?.library?.appEvent(event)
                switch event {
                case 1: self?.stayAwake()
                case 2: self?.endBackgroundTask()
                case 3: self?.logDrawing("back from Home")
                default: break
                }
            }
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.willTerminateNotification, object: nil, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.crashed else { return }
                    self.library?.request(.terminate)
                }
            })
        }

        /// Keeps the app awake after Home for as long as iOS allows (about half a minute): saves the game writes from a
        /// thread get done, and an app swiped away while awake is told so, which is when a game that saves only as its
        /// window closes is asked to close. It is not asked on Home itself: the player may come back, and would find a
        /// "Quit?" dialog or a game that has shut itself down.
        private func stayAwake() {
            endBackgroundTask()
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Godot save") { [weak self] in
                self?.endBackgroundTask()
            }
        }

        private func endBackgroundTask() {
            guard backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }

        /// Whether Godot draws again after a pause or Home: a game that comes back frozen leaves this in its log.
        private func logDrawing(_ moment: String) {
            guard let library, library.status == .running else { return }
            let before = library.frames
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, let library = self.library, library.status == .running else { return }
                let drawn = library.frames &- before
                OPLog.log(
                    .runtime,
                    drawn > 0 ? .info : .error,
                    "godot \(moment): \(drawn) frames in 2 s",
                    session: configuration?.sessionID
                )
            }
        }

        public func pause() async {
            let frame = window?.rootViewController?.view.frozenFrame()
            library?.request(.pause)
            host?.showFrozenFrame(frame)
        }

        public func resume() async {
            host?.hideFrozenFrame()
            library?.request(.run)
            logDrawing("resumed")
        }

        /// Keys from the host's touch controls; Godot reads touches and controllers itself.
        public func send(_ input: GameInputEvent) {
            switch input {
            case let .keyDown(key): library?.key(key.godotName, pressed: true)
            case let .keyUp(key): library?.key(key.godotName, pressed: false)
            case let .text(text):
                for ch in text {
                    let name = ch == " " ? "Space" : String(ch).uppercased()
                    library?.key(name, pressed: true)
                    library?.key(name, pressed: false)
                }
            default: break
            }
        }

        public func handleMemoryPressure(_ level: MemoryPressureLevel) {
            // Logged only: UIKit's memory warning already reaches Godot (observeLifecycle), and this stream also
            // reports the return to .normal, which is no warning.
            OPLog.log(.memory, .default, "godot session under \(level.rawValue) memory pressure", session: configuration?.sessionID)
        }

        public func stop(reason: RuntimeStopReason) async -> TeardownVerdict {
            guard let library, library.status != .idle else { return .clean }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            endBackgroundTask()
            stopping = true
            if case .crash = reason {
                crashed = true
            }
            if !crashed {
                // Many PC games save when their window closes, some a few frames later. One that asks "Quit?" instead
                // never ends by itself. The pause menu's frozen picture stays up, so the player does not see that.
                library.request(.close)
                let deadline = ContinuousClock.now + .seconds(1.5)
                while library.status == .running, !crashed, ContinuousClock.now < deadline {
                    // In a task of its own: this one may be a cancelled launch's, where a sleep returns at once.
                    await Task { try? await Task.sleep(for: .milliseconds(10)) }.value
                }
            }
            library.request(crashed ? .abandon : .stop)
            pumping = false
            CFRunLoopStop(CFRunLoopGetMain())
            host?.releaseEngineWindow(window)
            window?.isHidden = true
            window = nil
            OPLog.log(.runtime, .info, "godot stopped (\(reason)): slotSpent", session: configuration?.sessionID)
            return .slotSpent
        }
    }

    /// The Game Tools' view of a Godot game: the script variables of /root's children (autoloads) and of the current
    /// scene, answered by the framework's bridge (`op_godot_state`) on the main thread, between two frames.
    extension GodotRuntime: StateInspecting {
        public var stateCapabilities: StateCapabilities { library?.hasState == true ? [.store, .live, .nested] : [] }

        public func inspect(_ request: StateInspectionRequest) async throws -> StateInspectionResult {
            guard let body = StateWire.request(request) else { throw StateBridgeError.engine("not a Godot target") }
            let reply = try send(body)
            if let error = StateWire.error(in: reply) {
                throw error
            }
            return StateWire.inspectionResult(reply, for: request)
        }

        public func mutate(_ mutation: StateMutation) async -> StateMutationResult {
            guard let body = StateWire.mutationRequest(mutation) else { return .rejected(mutation, "not a Godot target") }
            do {
                let reply = try send(body)
                if let error = StateWire.error(in: reply) {
                    throw error
                }
                return StateWire.mutationResult(reply, for: mutation)
            } catch StateBridgeError.notInGame {
                return .rejected(mutation, "The game has not started yet.")
            } catch let StateBridgeError.engine(message) {
                return .rejected(mutation, message)
            } catch {
                return .rejected(mutation, String(describing: error))
            }
        }

        private func send(_ body: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: body)
            guard data.count <= 256 << 10, let json = String(data: data, encoding: .utf8) else {
                throw StateBridgeError.engine("request too large")
            }
            guard let text = library?.state(json) else { throw StateBridgeError.notInGame }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                throw StateBridgeError.engine("unreadable reply")
            }
            return object
        }
    }

    private extension GameKey {
        /// Godot's key name (`find_keycode`): "ArrowUp" → "Up", "KeyZ" → "Z", "ShiftLeft" → "Shift".
        var godotName: String {
            if rawValue.hasPrefix("Arrow") {
                return String(rawValue.dropFirst(5))
            }
            if rawValue.hasPrefix("Key") || rawValue.hasPrefix("Digit") {
                return domKey.uppercased()
            }
            if rawValue == "Space" {
                return "Space"
            }
            if rawValue.hasPrefix("Control") {
                return "Ctrl"
            }
            return domKey
        }
    }
#endif
