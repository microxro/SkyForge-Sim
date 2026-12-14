// SKYFORGE — Apache-2.0
// Quick Flight screen: Metal world (sky, terrain, SkyWorld objects, aircraft), the SF-1 Trainer
// flight model at 120 Hz, touch/keyboard/gamepad input and a compact SF-1000 PFD overlay.
#if canImport(SwiftUI) && canImport(MetalKit)
import SwiftUI
import MetalKit
import simd
import SFRender
import SFWorldGen
import SFPreview
import SFInput
import SFInstruments
import SFQuickFlight
import SFPerf
import SFPlatform
import SFContent
import SFImagery
import SFAtmosphere
import SFWeather
import SFFlightModel
import SFGameplay
import SFCareer
import SFGameplayUI
import SFTraffic
import SFATC
import SFTutorial
import SFAudio
import SFSettings

/// Where Quick Flight takes place.
public enum QuickFlightLocation: Hashable, Sendable {
    /// The procedural SkyWorld airfield (fully offline).
    case skyWorld
    /// A real airport with free orthoimagery and elevation tiles (network once, then cached).
    case realAirport(ident: String, name: String)
    /// Any point on Earth, with no airport: a zero-length frame at the point (terrain, imagery and buildings stream in).
    case anyPoint(latitude: Double, longitude: Double)

    public static let merrittIsland = QuickFlightLocation.realAirport(ident: "KCOI", name: "Merritt Island, Florida")
    /// The default start: the first showcase airport (imagery and elevation ship in the app).
    public static let defaultStart = QuickFlightLocation.realAirport(ident: Showcase.defaultAirport.ident, name: Showcase.defaultAirport.name)

    /// METAR stations for the live sky, nearest first (KCOI itself does not report; Titusville and Melbourne do).
    public var metarStations: [String] {
        switch self {
        case .skyWorld, .anyPoint: []
        case .realAirport(let ident, _): Showcase.airports.first { $0.ident == ident }?.metarStations ?? [ident]
        }
    }

    public var title: String {
        switch self {
        case .skyWorld: "SkyWorld airfield (procedural)"
        case .realAirport(let ident, let name): "\(name) (\(ident), real imagery)"
        case .anyPoint(let lat, let lon): String(format: "%.3f, %.3f (any point, real imagery)", lat, lon)
        }
    }
}

/// The time of day a player picks in Quick Flight. Each maps to an SFPreview lighting preset, which sets the sun,
/// the sky, the stars (night sky pass) and the exposure together.
public enum FlightTimeOfDay: String, CaseIterable, Sendable {
    case dawn, day, dusk, night

    public var label: String {
        switch self {
        case .dawn: "Dawn"
        case .day: "Day"
        case .dusk: "Dusk"
        case .night: "Night"
        }
    }

    public var preset: TimePreset {
        switch self {
        case .dawn: .sunrise
        case .day: .midday
        case .dusk: .dusk
        case .night: .night
        }
    }
}

@MainActor
final class QuickFlightController: NSObject, ObservableObject, MTKViewDelegate {
    enum Status: Equatable { case loading(String), ready, failed(String) }
    @Published var status: Status = .loading("Building the airfield…")
    @Published var hud = InstrumentData()
    @Published var crashed = false
    /// In-cockpit view (3D panel with a live SF-1000 PFD) instead of the chase camera.
    @Published var cockpit = false
    /// Time of day the player chose: sets the sun, sky, stars and exposure together.
    @Published var timeOfDay: FlightTimeOfDay = .day {
        didSet { if timeOfDay != oldValue { renderer?.setLighting(lightingForTimeOfDay()) } }
    }
    /// Sun azimuth and camera height for the lighting (the real airport and SkyWorld differ).
    private var lightingAzimuth: Double = 200
    private var lightingHeight: Double = 300
    private func lightingForTimeOfDay() -> LightingSetup {
        LightingSetup.physicalPreset(timeOfDay.preset, azimuthDegrees: lightingAzimuth, cameraHeightMetres: lightingHeight)
    }
    private var pfdBusy = false
    /// Camera-following sharp imagery (texture streaming): the loaded region, its tile sources and state.
    private var realRegion: RealWorldRegion?
    private var tileTransport: (any HTTPTransport)?
    private var photoCrowns: [ImageryDelighting.Crown] = []
    private var tileCache: KeyedCache?
    private var detailBusy = false
    private var lastDetailPosition: SIMD3<Double>?
    @Published var attribution: [String] = []
    /// SkyWorld detail for this device tier (used directly, or as the offline fallback).
    private var skyWorldDetail: QuickFlightDetail = .phone

    private(set) var world: any FlightWorld
    private(set) var session: QuickFlightSession
    /// Aircraft, AI, weapons and mission logic that run on top of the flight session.
    private(set) var director: GameplayDirector
    @Published var gameplayHUD: GameplayHUD?
    @Published var missionResult: MissionResult?
    @Published var unlockMessage: String?
    private var touchdownDetector = TouchdownDetector()
    /// The first-flight lessons, when this flight was started from the tutorial. Nil for ordinary flights.
    @Published var tutorial: TutorialEngine?
    private var tutorialElapsed: Double = 0
    /// A free flight is recorded to the career once, at its first landing or crash.
    private var careerRecorded = false
    /// Ground distance flown so far (m), for airline leg scoring.
    private var odometerM = 0.0
    /// AI traffic, the tower and ownship in the tower's picture, for free flight only (missions keep their own rules).
    private(set) var tower: TowerSession?
    /// The tower's last messages, shown under the HUD.
    @Published var atcLines: [String] = []
    /// The clearance the tower is waiting on from the pilot, with its readback choices.
    @Published private(set) var ownshipPrompt: OwnshipPrompt?
    /// Speaks the tower's messages with Apple's on-device voice. Off until the pilot turns it on.
    @Published var atcVoice = false
    private let speaker = AVSpeechATCSpeaker()
    let spec: PlaneSpec
    let mission: MissionDefinition?
    private let controlFilter: ControlFilter?
    private var resultSaved = false
    /// Weapon controls set by the on-screen buttons (cannon is held, launch and cycle are one-shot).
    var fireHeld = false
    private var launchRequested = false
    private var cycleRequested = false
    private var radarLaunchRequested = false
    /// Radar and countermeasure buttons, one-shot like launch and cycle (the director sees rising edges).
    private var radarCycleRequested = false
    private var radarLockRequested = false
    private var flareRequested = false
    private var chaffRequested = false
    let touchLayout = TouchSettingsStore.load()
    /// Chase-camera pinch distance and two-finger orbit.
    var chaseControl = ChaseCameraControl()
    var touch = InputMapper.DeviceState()
    /// Keyboard and mouse: held throttle and trim, mouse yoke, scroll, and mouse-look.
    let keyboardMouse = KeyboardMouseInput()
    /// Procedural flight audio. Started on attach with the saved audio and gameplay settings.
    private var audio: ProceduralAudioEngine?
    private var renderer: WorldRenderer?
    private var governor: QualityGovernor?
    /// The view this controller draws into, and the frame rate the user chose (Settings > Frame rate cap).
    private weak var mtkView: MTKView?
    private var userFPS = 60

    /// Applies a Settings frame-rate cap to the running view and to the governor's budget, live.
    func applyFrameRateCap(_ cap: FrameRateCap) {
        userFPS = cap.preferredFPS
        mtkView?.preferredFramesPerSecond = userFPS
        governor?.setTargetFPS(userFPS)
    }

    /// Applies a governor plan to the renderer and the view's frame rate. The plan's own cap only lowers the user's cap.
    private func applyGovernedPlan(_ plan: QualityPlan) {
        renderer?.applyQuality(plan, base: qualityBase)
        mtkView?.preferredFramesPerSecond = plan.fpsCap > 0 ? min(plan.fpsCap, userFPS) : userFPS
    }

    /// Memory pressure from the stability monitor: step the quality ladder down one level and trim the caches.
    func handleMemoryPressure(_ p: MemoryPressure) {
        guard p != .normal, governor != nil else { renderer?.relieveMemoryPressure(p); return }
        governor?.stepDown()
        if let plan = governor?.plan { applyGovernedPlan(plan) }
        renderer?.relieveMemoryPressure(p)
    }
    private var qualityBase: WorldRenderer.Settings = .high
    private var depth: MTLTexture?
    private var last: CFTimeInterval?
    private var hudCounter = 0
    private let start: QuickFlightStart
    let location: QuickFlightLocation

    /// The flight school lesson being flown, if any. Its result is recorded to the course on landing.
    let lesson: FlightLesson?

    init(start: QuickFlightStart, location: QuickFlightLocation, aircraft: PlaneSpec, mission: MissionDefinition?,
         tutorial withTutorial: Bool = false, lesson: FlightLesson? = nil) {
        self.start = start
        self.location = location
        self.lesson = lesson
        spec = aircraft
        self.mission = mission
        tutorial = withTutorial ? TutorialEngine() : nil
        let filter = GameplayDirector.makeControlFilter(for: aircraft)
        controlFilter = filter
        let provisional = QuickFlightWorld()
        world = provisional
        let built = Self.makeFlight(world: provisional, start: start, spec: aircraft, mission: mission, filter: filter)
        session = built.session
        director = built.director
        tower = Self.makeTower(world: provisional, mission: mission, onRunway: start == .runway)
        super.init()
    }

    /// The traffic and the tower for a free flight at this world's runway. Missions get them only when they set `traffic`.
    private static func makeTower(world: any FlightWorld, mission: MissionDefinition?, onRunway: Bool) -> TowerSession? {
        guard mission == nil || mission?.traffic == true else { return nil }
        let runway = TrafficRunway(threshold: world.runwayThreshold, heading: world.runwayHeading,
                                   length: world.runwayLengthMetres, elevation: world.runwayElevation)
        return TowerSession(runway: runway, startsOnRunway: onRunway)
    }

    /// A flight session and director for a world: the aircraft, its wind and (for missions) the airborne start.
    private static func makeFlight(world: any FlightWorld, start: QuickFlightStart, spec: PlaneSpec,
                                   mission: MissionDefinition?, filter: ControlFilter?) -> (session: QuickFlightSession, director: GameplayDirector) {
        let frame = RunwayFrame(world: world)
        let wind = mission?.wind.windNED(runwayHeading: frame.heading) ?? .zero
        var s = QuickFlightSession(world: world, start: start, aircraft: spec.config, approachSpeed: spec.approachSpeed,
                                   approachFlaps: spec.approachFlaps, wind: wind)
        if let m = mission {
            let (state, inputs) = GameplaySession.makeInitialState(spawn: m.spawn, aircraft: spec, frame: frame, wind: wind,
                                                                   terrain: FlightWorldTerrain(world))
            s.place(state: state, inputs: inputs)
        }
        s.inputFilter = filter
        // Keyboard and mouse defaults sit above the flight defaults. Touch layout (sensitivity, curve) and the
        // player's saved bindings sit above those.
        // Controls settings (dead zones, pitch inversion, touch sensitivity) apply to the default and touch layers.
        let controls = SettingsStore.current().controls
        func tune(_ p: BindingProfile) -> BindingProfile {
            p.tuned(invertPitch: controls.invertPitch, deadZoneScale: controls.deadZoneScale,
                    touchSensitivity: controls.touchSensitivity)
        }
        s.mapper = InputMapper(profiles: [tune(.defaults), .keyboardMouseDefaults, tune(TouchSettingsStore.load().profile), BindingsStore.load()])
        s.gearDownBelowSpeed = GameplayDirector.gearDownSpeed(for: spec)
        return (s, GameplayDirector(aircraft: spec, frame: frame, mission: mission))
    }

    private func resetFlight(_ start: QuickFlightStart) {
        let built = Self.makeFlight(world: world, start: start, spec: spec, mission: mission, filter: controlFilter)
        session = built.session
        director = built.director
        touchdownDetector = TouchdownDetector()
        careerRecorded = false   // a restarted free flight is a new flight, recorded at its own landing or crash
        gameplayHUD = nil; missionResult = nil; unlockMessage = nil; resultSaved = false
        fireHeld = false
        tower = Self.makeTower(world: world, mission: mission, onRunway: start == .runway)
        atcLines = []
        ownshipPrompt = nil
    }

    func launchMissile() { launchRequested = true }
    func cycleTarget() { cycleRequested = true }
    func launchRadarMissile() { radarLaunchRequested = true }
    func cycleRadar() { radarCycleRequested = true }
    func lockRadarTarget() { radarLockRequested = true }
    func deployFlare() { flareRequested = true }
    func deployChaff() { chaffRequested = true }
    func pinchChase(scale: Double) { chaseControl.pinch(scale: scale) }
    func dragChase(points: Double) { chaseControl.drag(points: points) }

    func attach(_ view: MTKView) {
        guard let device = view.device ?? MTLCreateSystemDefaultDevice() else { status = .failed("No Metal device."); return }
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.framebufferOnly = false
        mtkView = view
        userFPS = SettingsStore.current().graphics.frameRateCap.preferredFPS
        view.preferredFramesPerSecond = userFPS
        view.delegate = self
        let tier = DeviceTierDetector.detect(device: device)
        skyWorldDetail = tier == .low ? .phone : (tier == .medium ? .tablet : .desktop)
        let real: Bool
        if case .skyWorld = location { real = false } else { real = true }
        lightingAzimuth = real ? 200 : 255
        lightingHeight = real ? 300 : world.runwayElevation + 50
        timeOfDay = real ? .day : .dusk
        let lighting = lightingForTimeOfDay()
        do { renderer = try WorldRenderer(device: device, colorFormat: .bgra8Unorm, lighting: lighting) }
        catch { status = .failed("Renderer: \(error)"); return }
        do { try renderer?.setCockpit(Cockpit.mesh(), screen: Cockpit.pfdCorners.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }) }
        catch { attribution.append("Cockpit view unavailable: \(error)") }
        // Fair-weather cumulus; march quality by device tier (the march runs at half resolution).
        renderer?.clouds = .fairWeather
        qualityBase = tier == .low ? .low : (tier == .medium ? .medium : .high)
        // Saved scene density: vegetation density (trees) and the level-of-detail distance (tree draw distance).
        let graphics = SettingsStore.current().graphics
        qualityBase.vegetationDensity = Float(graphics.vegetationDensity)
        qualityBase.drawDistanceScale = Float(graphics.lodDistance)
        renderer?.apply(qualityBase)
        governor = QualityGovernor(tier: PerfTier(deviceTier: tier), targetFPS: userFPS)
        startAudio()
        switch location {
        case .skyWorld:
            let detail: QuickFlightDetail = tier == .low ? .phone : (tier == .medium ? .tablet : .desktop)
            loadSkyWorld(detail: detail)
        case .realAirport(let ident, let name):
            let detail: RealWorldDetail = tier == .low ? .phone : (tier == .medium ? .tablet : .desktop)
            loadRealAirport(ident: ident, name: name, detail: detail)
        case .anyPoint(let lat, let lon):
            let detail: RealWorldDetail = tier == .low ? .phone : (tier == .medium ? .tablet : .desktop)
            loadRealAirport(ident: "", name: String(format: "%.3f, %.3f", lat, lon), detail: detail, point: (lat, lon))
        }
    }

    private func loadSkyWorld(detail: QuickFlightDetail) {
        let world = QuickFlightWorld()
        let aircraftID = spec.id
        Task.detached(priority: .userInitiated) {
            let env = world.buildEnvironmentInstanced(detail: detail)
            let trees = RealWorldRenderData.trees(env.trees)
            let aircraft = QuickFlightWorld.aircraftMesh(for: aircraftID)
            await MainActor.run {
                do {
                    try self.renderer?.setEnvironment(env.soup)
                    try self.renderer?.setTrees(trees)
                    try self.renderer?.setAircraft(aircraft)
                    self.status = .ready
                } catch { self.status = .failed("Upload: \(error)") }
            }
        }
    }

    private func loadRealAirport(ident: String, name: String, detail: RealWorldDetail, point: (Double, Double)? = nil) {
        status = .loading("Loading \(name)…")
        let start = self.start
        let aircraftID = spec.id
        let stations = location.metarStations
        Task.detached(priority: .userInitiated) {
            do {
                let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                let cache = try? KeyedCache(root: caches.appendingPathComponent("SkyforgeTiles", isDirectory: true))
                // Bundled showcase tiles first (offline), then the network, then the on-disk cache.
                let transport = Showcase.transport(for: ident, fallback: URLSessionTransport())
                let progress: @Sendable (String) -> Void = { msg in
                    Task { @MainActor in self.status = .loading(msg) }
                }
                let region: RealWorldRegion
                if let point {
                    region = try await RealWorldRegion.load(latitude: point.0, longitude: point.1, detail: detail,
                                                            transport: transport, cache: cache, progress: progress)
                } else {
                    region = try await RealWorldRegion.load(airport: ident, detail: detail, transport: transport,
                                                            cache: cache, progress: progress)
                }
                await MainActor.run { self.status = .loading("Building terrain and trees…") }
                let data = RealWorldRenderData(region: region)
                // Live sky from the nearest METAR (keyless aviationweather.gov); fair-weather cumulus if none answers.
                let weather = await WeatherClouds.live(stations: stations, fieldElevation: region.runwayElevation,
                                                       service: METARService(transport: URLSessionTransport(), cache: cache))
                let aircraft = QuickFlightWorld.aircraftMesh(for: aircraftID)
                await MainActor.run {
                    do {
                        try self.renderer?.applyRealAirport(data, fieldElevation: region.runwayElevation, clouds: weather?.layer)
                        try self.renderer?.setAircraft(aircraft)
                        self.world = region
                        self.realRegion = region
                        self.photoCrowns = data.photoCrowns
                        self.tileTransport = transport
                        self.tileCache = cache
                        self.resetFlight(start)
                        self.attribution = region.attribution + (weather.map { ["Weather: \($0.raw) (aviationweather.gov)"] } ?? [])
                        self.status = .ready
                    } catch { self.status = .failed("Upload: \(error)") }
                }
            } catch {
                // Offline fallback: fly the procedural SkyWorld airfield instead of stopping.
                await MainActor.run {
                    self.attribution = ["Could not load \(name) (\(error.localizedDescription)); flying the offline SkyWorld airfield instead."]
                    self.loadSkyWorld(detail: self.skyWorldDetail)
                }
            }
        }
    }

    /// Rasterizes the PFD off the main thread (~15 Hz) and uploads it to the cockpit screen.
    private func refreshCockpitPFD() {
        guard !pfdBusy else { return }
        pfdBusy = true
        let d = session.data
        Task.detached(priority: .userInitiated) {
            let w = 512, h = 320
            let img = Raster2D.render(PFD.draw(d, options: PFDOptions(), width: Double(w), height: Double(h)), width: w, height: h)
            let bytes = img.bytes()
            await MainActor.run {
                self.renderer?.updateCockpitScreen(rgb: bytes, width: w, height: h)
                self.pfdBusy = false
            }
        }
    }

    func restart(_ s: QuickFlightStart) {
        resetFlight(mission == nil ? s : start)
        crashed = false
        if var t = tutorial { t.restartLesson(); tutorial = t }   // a crash restarts the lesson, not the whole tutorial
    }

    /// Runs on the tutorial's own schedule (every other frame) so the prompts do not redraw every frame.
    private func stepTutorial() {
        guard var t = tutorial, !t.isFinished else { return }
        t.update(tutorialSnapshot(), dt: tutorialElapsed)
        tutorialElapsed = 0
        tutorial = t
    }

    func tutorialGotIt() { guard var t = tutorial else { return }; t.confirm(); tutorial = t }
    func tutorialSkip() { guard var t = tutorial else { return }; t.skip(); tutorial = t }

    /// The aircraft state the lessons check, read from the same instruments the panel shows.
    func tutorialSnapshot() -> TutorialSnapshot {
        let d = session.data
        return TutorialSnapshot(
            indicatedAirspeedKt: d.indicatedAirspeedKt, groundSpeedKt: d.groundSpeedKt,
            altitudeAGLFt: session.heightAboveGround * 3.28084, verticalSpeedFpm: d.verticalSpeedFpm,
            pitchDeg: d.pitchDeg, rollDeg: d.rollDeg, headingDeg: d.headingDeg,
            runwayHeadingDeg: world.runwayHeading * 180 / .pi,
            onGround: session.lastOutputs?.weightOnWheels ?? (session.heightAboveGround < 1),
            throttle: session.inputs.throttle, flapsFraction: d.flapsFraction)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { depth = nil }

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = min(0.1, last.map { now - $0 } ?? 0)
        last = now
        guard status == .ready, let r = renderer, let drawable = view.currentDrawable,
              let cmd = r.queue.makeCommandBuffer() else { return }
        var device = GameControllerInput.poll()
        device.analog.merge(touch.analog) { a, b in abs(a) > abs(b) ? a : b }
        device.pressed.formUnion(touch.pressed)
        let km = keyboardMouse.poll(dt: dt)
        device.analog.merge(km.state.analog) { a, b in abs(a) > abs(b) ? a : b }
        device.pressed.formUnion(km.state.pressed)
        device.modifiers.formUnion(km.state.modifiers)
        session.applyLook(km.look, dt: dt)
        session.update(realDt: dt, device: device)
        stepGameplay(dt: dt)
        stepTraffic(dt: dt)
        updateAudio()
        let tex = drawable.texture
        if depth == nil || depth!.width != tex.width || depth!.height != tex.height {
            depth = try? r.makeDepth(width: tex.width, height: tex.height)
        }
        guard let depth else { return }
        let camera: WorldCamera
        r.cockpitView = cockpit
        if cockpit {
            let ck = session.cockpitCamera()
            camera = WorldCamera(position: ck.position, target: ck.target, verticalFOVDeg: 62, up: ck.up, near: 0.05)
            if hudCounter % 4 == 0 { refreshCockpitPFD() }
        } else {
            let cam = session.chaseCamera(distance: chaseControl.distance, orbit: chaseControl.orbit)
            camera = WorldCamera(position: cam.position, target: cam.target)
        }
        // Round 5 ocean inputs, live each frame: wind from the flight environment and this aircraft as a wake on
        // water. ENU convention: x east, y north; headings are radians from east, counter-clockwise.
        do {
            let w = session.environment.windNED
            r.oceanWindSpeed = Float((w.x * w.x + w.y * w.y).squareRoot())
            r.oceanWindDirection = Float(atan2(w.x, w.y))   // NED wind (north, east) to ENU heading of the air mass
            r.vegetationWind = VegetationWind.uniform(windNED: w)   // trees and grass sway with the live wind
            let v = session.state.velocityNED
            let groundSpeed = (v.x * v.x + v.y * v.y).squareRoot()
            let wake = OceanWake.aircraft(position: SIMD2(Float(session.positionENU.x), Float(session.positionENU.y)),
                                          heading: Float(atan2(v.x, v.y)), speed: Float(groundSpeed),
                                          wingspan: Float(spec.config.wingSpan))
            r.oceanWakes = wake.map { [$0] } ?? []
        }
        let c = session.bodyToENUColumns
        // AI traffic: NED snapshots to ENU poses. Heading is NED (0 = north), so body x is (sin h, cos h, 0) in ENU.
        r.trafficPoses = (tower?.aircraftSnapshots ?? []).map { t in
            let h = t.heading
            return WorldRenderer.TrafficPose(position: SIMD3(t.positionNED.y, t.positionNED.x, -t.positionNED.z),
                                             bodyToENU: simd_double3x3(columns: (SIMD3(sin(h), cos(h), 0),
                                                                                 SIMD3(cos(h), -sin(h), 0),
                                                                                 SIMD3(0, 0, -1))))
        }
        // AI traffic lights: nav red and green at the wingtips, white at the tail, strobe on top. Offsets are body
        // metres (x forward, y right, z down), approximate for the traffic types. Drawn by the night-light pass.
        r.trafficLights = r.trafficPoses.enumerated().flatMap { (i, pose) -> [NightLight] in
            let m = pose.bodyToENU
            func at(_ b: SIMD3<Double>) -> SIMD3<Float> {
                let e = m.columns.0 * b.x + m.columns.1 * b.y + m.columns.2 * b.z + pose.position
                return SIMD3(Float(e.x), Float(e.y), Float(e.z))
            }
            let phase = Float((i * 37) % 100) / 100
            return [NightLight(position: at(SIMD3(0, -6, 0)), kind: .navRed),
                    NightLight(position: at(SIMD3(0, 6, 0)), kind: .navGreen),
                    NightLight(position: at(SIMD3(-7, 0, 0)), kind: .navWhite),
                    NightLight(position: at(SIMD3(0, 0, -1.5)), kind: .strobe, phase: phase)]
        }
        let encodeStart = CACurrentMediaTime()
        do {
            try r.encode(cmd: cmd, colour: tex, depth: depth, camera: camera,
                         aircraftPosition: session.positionENU, aircraftBodyToENU: simd_double3x3(columns: (c.0, c.1, c.2)))
        } catch {
            status = .failed("Rendering stopped: \(error)")   // say so instead of showing a blank view
            return
        }
        cmd.present(drawable)
        cmd.commit()
        // Feed the governor: GPU time from the most recent completed frame, CPU time as this frame's encode cost.
        let encodeMS = (CACurrentMediaTime() - encodeStart) * 1_000
        if let plan = governor?.update(GovernorSample(gpuMS: r.frameTelemetry.lastGPUMS, cpuMS: encodeMS), now: now) {
            applyGovernedPlan(plan)
        }
        hudCounter += 1
        tutorialElapsed += dt
        if hudCounter % 2 == 0 {
            hud = session.data; crashed = session.crashed
            stepTutorial()
            if mission != nil || !spec.armament.isEmpty { gameplayHUD = director.hud(mach: machNumber, time: session.time) }
        }
        if hudCounter % 60 == 0 { refreshDetail() }
    }

    private var machNumber: Double {
        EnvelopeMath.mach(trueAirspeed: session.lastOutputs?.trueAirspeed ?? 0, altitudeMSL: session.state.altitude)
    }

    /// Steps AI traffic and the tower, and gives the aircraft the wakes of the heavy traffic near it.
    private func stepTraffic(dt: Double) {
        guard tower != nil else { return }
        let report = OwnshipReport(config: session.aircraft, positionNED: session.state.positionNED,
                                   velocityNED: session.state.velocityNED,
                                   onGround: session.lastOutputs?.weightOnWheels ?? false)
        if let decided = tower?.step(dt: dt, ownship: report, wind: ATCWind(windNED: session.environment.windNED)) {
            if atcVoice {
                for instruction in decided { speaker.speak(instruction.text) }
            }
            atcLines = tower?.lines ?? []
            ownshipPrompt = tower?.prompt
        }
        session.setWakes(tower?.traffic.wakesNear(session.state.positionNED) ?? [])
    }

    /// The pilot's readback choice for the tower's prompt. The tap that answers it.
    func answerTower(choice: Int) {
        _ = tower?.readback(choice: choice)
        atcLines = tower?.lines ?? []
        ownshipPrompt = tower?.prompt
    }

    /// Runs AI, weapons, the envelope monitor and the mission against the flight, once per frame.
    /// Feeds the landing detector while the aircraft is low. Logs the touchdown rate once per flight.
    private func trackTouchdown() {
        guard touchdownDetector.event == nil, session.heightAboveGround < 50, !session.crashed else { return }
        let frame = RunwayFrame(world: world)
        let s = session.state
        let pos = SIMD2(s.positionNED.y, s.positionNED.x)          // ENU: east, north
        let h = frame.heading
        let along = (pos.x - frame.threshold.x) * sin(h) + (pos.y - frame.threshold.y) * cos(h)
        let lateral = (pos.x - frame.threshold.x) * cos(h) - (pos.y - frame.threshold.y) * sin(h)
        let sample = TouchdownSample(time: session.time, heightAGLM: session.heightAboveGround, sinkMPS: s.velocityNED.z,
                                     offsetM: lateral, distancePastThresholdM: along)
        if let e = touchdownDetector.feed(sample) {
            attribution.append(String(format: "Touchdown: %.0f fpm sink, %.0f m off centreline", e.sinkFPM, abs(e.offsetM)))
            recordFreeFlight(event: e)
        }
    }

    /// Records a free flight (not a mission, which saves through saveResult) into the pilot's career.
    private func recordFreeFlight(event: TouchdownEvent?) {
        guard !careerRecorded, mission == nil else { return }
        careerRecorded = true
        var report = FlightReport(kind: .freeFlight, aircraftID: spec.id, durationS: session.time,
                                  distanceM: odometerM, landed: event != nil, crashed: session.crashed,
                                  endedAt: Int(Date().timeIntervalSince1970))
        if let e = event { report.applyTouchdown(e) }
        attributeToActiveJob(&report)
        if let outcome = SaveStore(url: SaveStore.defaultURL).record(report) {
            attribution.append("Career: +\(outcome.xpGained) XP\(outcome.leveledUpTo.map { ", level \($0)" } ?? "")")
        }
    }

    /// Credits the flight to the pilot's active job or airline leg. An airline leg needs the departure and the
    /// landing airport: both are matched from the real-world origin and the touchdown position, against the
    /// network airports. A landing more than 3 km from a listed airport records no arrival, so the leg fails.
    private func attributeToActiveJob(_ report: inout FlightReport) {
        guard let career = try? SaveStore(url: SaveStore.defaultURL).load(), let job = career.activeJob else { return }
        report.kind = .job(jobID: job.id)
        guard career.activeAirlineRoute != nil, let origin = realRegion?.origin else { return }
        let start = origin.coordinate(east: 0, north: 0)
        let s = session.state
        let touch = origin.coordinate(east: s.positionNED.y, north: s.positionNED.x)
        report.departureICAO = AirportMatch.nearest(latitude: start.latitude, longitude: start.longitude,
                                                    among: AirlineNetwork.airports)?.icao ?? ""
        report.arrivalICAO = AirportMatch.nearest(latitude: touch.latitude, longitude: touch.longitude,
                                                  among: AirlineNetwork.airports)?.icao
    }

    /// Starts the flight audio with the saved volumes. A failure (no output device) is noted and the flight goes on silent.
    private func startAudio() {
        let saved = SettingsStore.current()
        let engine = ProceduralAudioEngine()
        engine.masterVolume = Float(saved.audio.masterVolume)
        engine.engineVolume = Float(saved.audio.engineVolume)
        engine.ambientVolume = Float(saved.audio.ambientVolume)
        engine.stallHornEnabled = saved.gameplay.stallWarningAssist
        do { try engine.start(); audio = engine }
        catch { attribution.append("Audio unavailable: \(error.localizedDescription)") }
    }

    private func updateAudio() {
        guard let audio, let outputs = session.lastOutputs else { return }
        audio.update(time: session.state.time, state: session.state, outputs: outputs,
                     inputs: session.inputs, weather: .clear)
    }

    private func stepGameplay(dt: Double) {
        odometerM += hypot(session.state.velocityNED.x, session.state.velocityNED.y) * dt
        trackTouchdown()
        if session.crashed { recordFreeFlight(event: nil) }
        // Damage from the last step reaches the next flight step through the control path.
        session.inputFilter = GameplaySession.damagedControlFilter(base: controlFilter, damage: director.damage)
        guard !director.isFinished, let outputs = session.lastOutputs else { return }
        let snapshot = FlightSnapshot(time: session.time, state: session.state, outputs: outputs,
                                      flaps: session.inputs.flaps, heightAGL: session.heightAboveGround,
                                      crashed: session.crashed, crashReason: session.crashed ? "Crashed into the ground" : nil)
        director.advance(dt: dt, snapshot: snapshot,
                         weaponInput: WeaponInput(fireGun: fireHeld, launchMissile: launchRequested, cycleTarget: cycleRequested,
                                                  launchRadarMissile: radarLaunchRequested),
                         radarInput: RadarInput(cycleMode: radarCycleRequested, lockNext: radarLockRequested),
                         countermeasureInput: CountermeasureInput(flare: flareRequested, chaff: chaffRequested))
        launchRequested = false; cycleRequested = false; radarLaunchRequested = false
        radarCycleRequested = false; radarLockRequested = false
        flareRequested = false; chaffRequested = false
        if director.monitor.structuralFailure && !session.crashed { session.markCrashed() }
        // A shot-down airframe ends the flight, as the headless session does, with or without a mission.
        if director.damage.destroyed && !session.crashed { session.markCrashed() }
        if let result = director.runtime?.result, !resultSaved { saveResult(result) }
    }

    /// Records a finished mission in the pilot's progress file and reports anything it unlocked.
    private func saveResult(_ result: MissionResult) {
        resultSaved = true
        missionResult = result
        let store = ProgressStore(url: ProgressStore.defaultURL)
        var progress = store.load()
        let unlocked = progress.record(result)
        do { try store.save(progress) } catch { attribution.append("Could not save mission progress: \(error.localizedDescription)") }
        let report = FlightReport.fromMission(id: result.missionID, aircraftID: result.aircraftID, success: result.success,
                                              score: result.score, elapsed: result.elapsed, kills: result.kills,
                                              crashed: session.crashed, endedAt: Int(Date().timeIntervalSince1970))
        LogbookStore(url: LogbookStore.defaultURL).record(report)
        if let lesson, let verdict = try? FlightSchoolStore(url: FlightSchoolStore.defaultURL).recordLesson(lesson, result: result) {
            attribution.append("Instructor: " + verdict.debrief)
        }
        if let outcome = SaveStore(url: SaveStore.defaultURL).record(report), let lvl = outcome.leveledUpTo {
            attribution.append("Career: reached level \(lvl)")
        }
        let names = unlocked.aircraft.map(\.name) + unlocked.missions.map(\.title)
        if result.success && !names.isEmpty { unlockMessage = "Unlocked: " + names.joined(separator: ", ") }
    }

    /// Re-centres the sharp imagery layer ahead of the aircraft once it has drifted 40 % of its half extent:
    /// tiles come from the pack, the cache or the network, and the texture is built off the main thread,
    /// then swapped in (one detail texture at a time, so memory stays bounded).
    private func refreshDetail() {
        guard let region = realRegion, region.detailStreamable, !detailBusy, let r = renderer, let transport = tileTransport else { return }
        let p = session.positionENU
        let heading = lastDetailPosition.map { p - $0 } ?? .zero
        lastDetailPosition = p
        let target = region.detailCentre(position: p, velocity: heading)
        if let cur = r.detailImageryPlacement {
            let d = target - cur.centre
            if (d * d).sum().squareRoot() < cur.half * 0.4 { return }
        }
        detailBusy = true
        let cache = tileCache, crowns = photoCrowns
        nonisolated(unsafe) let builder = r
        Task.detached(priority: .utility) {
            var mosaic = await region.streamDetail(around: target, transport: transport, cache: cache)
            if mosaic != nil { ImageryDelighting.removePhotoTrees(&mosaic!, crowns: crowns) { x, y in region.ground.water(x, y) ?? 0 } }
            let prepared = mosaic.flatMap {
                try? builder.makeImagery(RealWorldRenderData.Imagery(centre: $0.centre, halfExtent: $0.halfExtent, size: $0.size, rgb: $0.rgb))
            }
            await MainActor.run {
                if let prepared { self.renderer?.setDetailImagery(prepared) }
                self.detailBusy = false
            }
        }
    }
}

#if os(macOS)
struct QuickFlightMetalView: NSViewRepresentable {
    let controller: QuickFlightController
    func makeNSView(context: Context) -> MTKView { let v = MTKView(); controller.attach(v); return v }
    func updateNSView(_ nsView: MTKView, context: Context) {}
}
#else
struct QuickFlightMetalView: UIViewRepresentable {
    let controller: QuickFlightController
    func makeUIView(context: Context) -> MTKView { let v = MTKView(); controller.attach(v); return v }
    func updateUIView(_ uiView: MTKView, context: Context) {}
}
#endif

public struct QuickFlightView: View {
    @StateObject private var controller: QuickFlightController
    @Environment(\.dismiss) private var dismiss

    private let onTutorialFinished: (() -> Void)?

    public init(start: QuickFlightStart = .runway, location: QuickFlightLocation = .skyWorld,
                aircraft: PlaneSpec = AircraftCatalog.sf1Trainer, mission: MissionDefinition? = nil,
                tutorial: Bool = false, lesson: FlightLesson? = nil, onTutorialFinished: (() -> Void)? = nil) {
        _controller = StateObject(wrappedValue: QuickFlightController(start: start, location: location,
                                                                      aircraft: aircraft, mission: mission,
                                                                      tutorial: tutorial, lesson: lesson))
        self.onTutorialFinished = onTutorialFinished
    }

    public var body: some View {
        flightScreen
            .dynamicTypeSize(Self.dynamicType(forTextScale: settings.accessibility.textScale))
            .onAppear { startMemoryMonitor() }
            .onDisappear { memoryMonitor.stop() }
    }

    /// System memory pressure steps the quality ladder down and trims caches. Never fatal; the warning path is only a hint.
    @State private var memoryMonitor = MemoryPressureMonitor()
    private func startMemoryMonitor() {
        let c = controller
        memoryMonitor.start { [weak c] pressure in
            Task { @MainActor in c?.handleMemoryPressure(pressure) }
        }
    }

    /// Settings are read when the flight opens, so a change applies to the next flight.
    private let settings = SettingsStore.current()

    /// Maps the Settings text size (0.75 ... 2.0) onto the system's Dynamic Type steps.
    static func dynamicType(forTextScale scale: Double) -> DynamicTypeSize {
        switch scale {
        case ..<0.9: return .small
        case ..<1.1: return .large
        case ..<1.3: return .xLarge
        case ..<1.5: return .xxLarge
        case ..<1.75: return .xxxLarge
        default: return .accessibility1
        }
    }

    private var flightScreen: some View {
        ZStack {
            QuickFlightMetalView(controller: controller).ignoresSafeArea()
            #if os(iOS)
            CameraGestureSurface(onPinch: { controller.pinchChase(scale: $0) },
                                 onDrag: { controller.dragChase(points: $0) },
                                 onDoubleTap: { controller.cockpit.toggle() })
                .ignoresSafeArea()
            #endif
            VStack {
                HStack(alignment: .top) {
                    Button("Close") { dismiss() }.buttonStyle(.borderedProminent)
                    Menu("Restart") {
                        Button("On the runway") { controller.restart(.runway) }
                        Button("On a 3° final") { controller.restart(.final) }
                    }
                    .buttonStyle(.bordered)
                    Menu("Time: \(controller.timeOfDay.label)") {
                        ForEach(FlightTimeOfDay.allCases, id: \.self) { t in
                            Button(t.label) { controller.timeOfDay = t }
                        }
                    }
                    .buttonStyle(.bordered)
                    Button(controller.cockpit ? "Chase view" : "Cockpit view") { controller.cockpit.toggle() }
                        .buttonStyle(.bordered)
                    if controller.tower != nil {
                        Button(controller.atcVoice ? "Tower voice on" : "Tower voice off") { controller.atcVoice.toggle() }
                            .buttonStyle(.bordered)
                    }
                    Spacer()
                    if !controller.cockpit && settings.hud.showHUD {
                        InstrumentCanvas(PFD.draw(controller.hud, options: PFDOptions()))
                            .frame(maxWidth: 360 * settings.hud.instrumentScale)
                            .background(.black.opacity(settings.accessibility.highContrastHUD ? 0.9 : 0))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding()
                if let hud = controller.gameplayHUD {
                    HStack(alignment: .top) {
                        MissionHUDView(hud: hud).frame(maxWidth: 380)
                        Spacer()
                    }
                    .padding(.horizontal)
                }
                if let prompt = controller.ownshipPrompt {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tower: \(prompt.text)").font(.caption).foregroundStyle(.white)
                        Text("Read back the clearance:").font(.caption2).foregroundStyle(Color.white.opacity(0.8))
                        ForEach(Array(prompt.options.enumerated()), id: \.offset) { index, option in
                            Button(option) { controller.answerTower(choice: index) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(8)
                    .background(.black.opacity(0.55))
                    .frame(maxWidth: 380, alignment: .leading)
                    .padding(.horizontal)
                }
                if !controller.atcLines.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(controller.atcLines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption).foregroundStyle(.white)
                        }
                    }
                    .padding(6)
                    .background(.black.opacity(0.45))
                    .frame(maxWidth: 380, alignment: .leading)
                    .padding(.horizontal)
                }
                Spacer()
                if let hud = controller.gameplayHUD, !controller.spec.armament.isEmpty, hud.status == .inProgress || hud.status == nil {
                    WeaponButtons(controller: controller, hasMissiles: controller.spec.armament.contains(.heatMissile),
                                  hasRadarMissiles: controller.spec.armament.contains(.radarMissile))
                }
                if let t = controller.tutorial {
                    TutorialCard(engine: t, gotIt: controller.tutorialGotIt, skip: controller.tutorialSkip,
                                 finish: { onTutorialFinished?(); dismiss() })
                        .frame(maxWidth: 420, alignment: .leading)
                        .padding(.horizontal)
                }
                if !controller.attribution.isEmpty {
                    Text(controller.attribution.joined(separator: " · "))
                        .font(.caption2).padding(6).background(.black.opacity(0.45)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                #if os(iOS)
                TouchFlightControls(layout: controller.touchLayout) { controller.touch = $0 }
                #else
                Text("W/S pitch · A/D roll · Q/E rudder · gamepad right trigger throttle · F/Shift+F flaps")
                    .font(.caption).padding(8).background(.black.opacity(0.4)).foregroundStyle(.white)
                #endif
            }
            switch controller.status {
            case .loading(let msg): ProgressView(msg).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            case .failed(let msg): Text(msg).padding().background(.red.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
            case .ready: EmptyView()
            }
            if let result = controller.missionResult {
                MissionResultCard(result: result, unlock: controller.unlockMessage,
                                  retry: { controller.restart(.runway) }, close: { dismiss() })
            } else if controller.crashed {
                VStack(spacing: 12) {
                    Text("Crashed").font(.title.bold())
                    if controller.tutorial != nil { Text("Your lesson restarts from the top.").font(.callout) }
                    Button("Restart on the runway") { controller.restart(.runway) }.buttonStyle(.borderedProminent)
                }
                .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }
}
private extension PerfTier {
    init(deviceTier: DeviceTier) {
        switch deviceTier {
        case .low: self = .low
        case .medium: self = .medium
        case .high: self = .high
        case .ultra: self = .ultra
        }
    }
}

#endif
