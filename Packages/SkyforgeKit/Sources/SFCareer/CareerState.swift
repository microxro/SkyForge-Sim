// SKYFORGE — Apache-2.0
// The player's persistent profile and the pipeline that turns a FlightReport into progress.
import Foundation

public struct ChallengeRecord: Codable, Sendable, Equatable {
    public var bestScore: Double
    public var medal: AwardMedal
    public var attempts: Int
}

public struct FlightLogEntry: Codable, Sendable, Equatable {
    public var report: FlightReport
    public var xpGained: Int
    public var creditsDelta: Int
}

public struct CareerState: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version = CareerState.currentVersion
    public var pilotName = "Pilot"
    public var xp = 0
    public var credits = Economy.startingCredits
    public var ownedAircraft: Set<String> = ["org.skyforge.sf1"]
    public var unlockedAchievements: Set<String> = []
    public var stats = CareerStats()
    public var challenges: [String: ChallengeRecord] = [:]
    public var completedMissions: Set<String> = []
    public var completedJobIDs: Set<String> = []
    public var claimedCampaignStages: Set<String> = []
    public var activeJob: Job?
    /// The scheduled airline leg accepted as the active job, if any. Its job id equals the route id.
    public var activeAirlineRoute: AirlineRoute?
    /// The bush contract the pilot has accepted, if any. Only one at a time, like jobs.
    public var activeBushContract: BushContract?
    /// Discovery ids already paid out (see BushExploration). Paid once, ever.
    public var bushDiscoveries: Set<String> = []
    public var log: [FlightLogEntry] = []        // most recent last, capped
    public var maintenance: [String: AircraftMaintenance] = [:]   // keyed by owned aircraft id
    public var firefighting = FirefightingRecord()
    public var airline = AirlineCareer()         // scheduled-route record: rank, reputation, on-time legs
    public init() {}

    enum CodingKeys: String, CodingKey {
        case version, pilotName, xp, credits, ownedAircraft, unlockedAchievements, stats, challenges
        case completedMissions, completedJobIDs, claimedCampaignStages, activeJob, activeAirlineRoute, log, maintenance, firefighting, airline
        case activeBushContract, bushDiscoveries
    }

    /// Tolerant decoding: every field optional so old saves survive new fields; result is always sanitised.
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = CareerState()
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? def.version
        pilotName = try c.decodeIfPresent(String.self, forKey: .pilotName) ?? def.pilotName
        xp = try c.decodeIfPresent(Int.self, forKey: .xp) ?? 0
        credits = try c.decodeIfPresent(Int.self, forKey: .credits) ?? def.credits
        ownedAircraft = try c.decodeIfPresent(Set<String>.self, forKey: .ownedAircraft) ?? def.ownedAircraft
        unlockedAchievements = try c.decodeIfPresent(Set<String>.self, forKey: .unlockedAchievements) ?? []
        stats = try c.decodeIfPresent(CareerStats.self, forKey: .stats) ?? CareerStats()
        challenges = try c.decodeIfPresent([String: ChallengeRecord].self, forKey: .challenges) ?? [:]
        completedMissions = try c.decodeIfPresent(Set<String>.self, forKey: .completedMissions) ?? []
        completedJobIDs = try c.decodeIfPresent(Set<String>.self, forKey: .completedJobIDs) ?? []
        claimedCampaignStages = try c.decodeIfPresent(Set<String>.self, forKey: .claimedCampaignStages) ?? []
        activeJob = try c.decodeIfPresent(Job.self, forKey: .activeJob)
        activeAirlineRoute = try? c.decodeIfPresent(AirlineRoute.self, forKey: .activeAirlineRoute)
        activeBushContract = try? c.decodeIfPresent(BushContract.self, forKey: .activeBushContract)
        bushDiscoveries = try c.decodeIfPresent(Set<String>.self, forKey: .bushDiscoveries) ?? []
        log = try c.decodeIfPresent([FlightLogEntry].self, forKey: .log) ?? []
        maintenance = try c.decodeIfPresent([String: AircraftMaintenance].self, forKey: .maintenance) ?? [:]
        firefighting = try c.decodeIfPresent(FirefightingRecord.self, forKey: .firefighting) ?? FirefightingRecord()
        airline = try c.decodeIfPresent(AirlineCareer.self, forKey: .airline) ?? AirlineCareer()
        sanitize()
    }

    public static let maxCredits = 2_000_000_000
    public static let maxXP = 1_000_000_000
    static func validID(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    /// Clamps numbers and bounds collections so a tampered or corrupt save can never trap or bloat memory.
    public mutating func sanitize() {
        for id in ownedAircraft where Economy.spec(id) == nil {
            credits += Economy.retiredAircraftRefunds[id] ?? 0   // refund once; the id is dropped below
        }
        xp = min(max(xp, 0), Self.maxXP)
        credits = min(max(credits, 0), Self.maxCredits)
        pilotName = String(pilotName.prefix(32))
        completedMissions = Set(completedMissions.filter(Self.validID).prefix(1_000))
        completedJobIDs = Set(completedJobIDs.prefix(5_000))
        claimedCampaignStages = Set(claimedCampaignStages.prefix(1_000))
        unlockedAchievements = unlockedAchievements.filter { id in AchievementCatalog.all.contains { $0.id == id } }
        ownedAircraft = ownedAircraft.filter { Economy.spec($0) != nil }
        ownedAircraft.insert("org.skyforge.sf1")
        maintenance = Self.sanitizedMaintenance(maintenance, owned: ownedAircraft)
        stats.sanitize()
        firefighting.sanitize()
        airline.sanitize()
        // A route only stays active while its job is the active job.
        if activeAirlineRoute != nil, activeJob?.id != activeAirlineRoute?.id { activeAirlineRoute = nil }
        // A tampered attempt count of Int.max would trap on the next `attempts += 1`; scores must stay finite.
        challenges = Dictionary(uniqueKeysWithValues: challenges.filter { Self.validID($0.key) }.prefix(500).map { entry -> (String, ChallengeRecord) in
            var r = entry.value
            r.bestScore = r.bestScore.isFinite ? min(max(r.bestScore, 0), 1_000_000) : 0
            r.attempts = min(max(r.attempts, 0), 1_000_000)
            return (entry.key, r)
        })
        // Each logged report is re-sanitised on load, not only when the next flight is applied.
        log = log.map { entry in
            var e = entry
            e.report = e.report.sanitized()
            return e
        }
        if log.count > Self.maxLogEntries { log.removeFirst(log.count - Self.maxLogEntries) }
        if let j = activeJob, !(j.distanceKm.isFinite && j.basePay >= 0 && j.basePay < 10_000_000 && j.deadlineMinutes.isFinite) { activeJob = nil }
        if let b = activeBushContract, !(b.distanceKm.isFinite && b.basePay >= 0 && b.basePay < 10_000_000 && b.deadlineMinutes.isFinite
                                          && b.weatherRisk.isFinite && (0...1).contains(b.weatherRisk) && b.passengers >= 0 && b.cargoKg.isFinite) {
            activeBushContract = nil
        }
        bushDiscoveries = Set(bushDiscoveries.filter { $0.utf8.count <= 64 }.prefix(500))
    }

    public var level: Int { Progression.level(forXP: xp) }
    public var rank: PilotRank { PilotRank.forLevel(level) }
    public static let maxLogEntries = 200

    public enum PurchaseError: Error, Sendable, Equatable { case unknownAircraft, alreadyOwned, levelTooLow(needed: Int), insufficientFunds(short: Int) }

    public mutating func buy(aircraftID: String, catalog: [HangarAircraft] = Economy.catalog) throws {
        guard let a = Economy.spec(aircraftID, in: catalog) else { throw PurchaseError.unknownAircraft }
        guard !ownedAircraft.contains(a.id) else { throw PurchaseError.alreadyOwned }
        guard level >= a.unlockLevel else { throw PurchaseError.levelTooLow(needed: a.unlockLevel) }
        guard credits >= a.purchasePrice else { throw PurchaseError.insufficientFunds(short: a.purchasePrice - credits) }
        credits -= a.purchasePrice
        ownedAircraft.insert(a.id)
    }

    /// Can the player take this aircraft out (owned, or rentable at their level)?
    public func canUse(aircraftID: String, catalog: [HangarAircraft] = Economy.catalog) -> Bool {
        guard let a = Economy.spec(aircraftID, in: catalog) else { return false }
        return ownedAircraft.contains(a.id) || level >= a.unlockLevel
    }

    /// Accept a job. Fails if one is already active or the aircraft cannot do it.
    public mutating func accept(job: Job, aircraft: HangarAircraft) -> Result<Void, JobRejection> {
        if activeJob != nil { return .failure(.alreadyHaveJob) }
        if completedJobIDs.contains(job.id) { return .failure(.alreadyHaveJob) }
        switch JobBoard.canFly(job, with: aircraft, level: level) {
        case .success: activeJob = job; return .success(())
        case .failure(let e): return .failure(e)
        }
    }

    /// Accept a scheduled airline leg. It becomes the active job, so the job settlement pays it, and the airline
    /// record (legs, reputation, rank) is updated when the flight is applied.
    public mutating func accept(airline route: AirlineRoute, aircraft: HangarAircraft, pilotRank: PilotRank) -> Result<Void, AirlineRejection> {
        if activeJob != nil || activeAirlineRoute != nil { return .failure(.jobInProgress) }
        if completedJobIDs.contains(route.id) { return .failure(.alreadyFlown) }
        if let problem = AirlineSchedule.canAccept(route, aircraft: aircraft, career: airline, pilotRank: pilotRank) {
            return .failure(problem)
        }
        activeJob = route.asJob()
        activeAirlineRoute = route
        return .success(())
    }

    /// Drops the active job or airline leg without paying or scoring it, so a leg that cannot be flown
    /// never blocks the rest of the career. Returns false when nothing was active.
    @discardableResult
    public mutating func abandonActiveJob() -> Bool {
        guard activeJob != nil || activeAirlineRoute != nil else { return false }
        activeJob = nil
        activeAirlineRoute = nil
        return true
    }

    /// Accept a bush contract. Fails if one is already active or the aircraft cannot reach the strip.
    public mutating func accept(bush contract: BushContract, aircraft: HangarAircraft) -> Result<Void, BushRejection> {
        if activeBushContract != nil { return .failure(.alreadyHaveContract) }
        switch BushRules.canFly(contract, with: aircraft, level: level) {
        case .success: activeBushContract = contract; return .success(())
        case .failure(let e): return .failure(e)
        }
    }
}

public struct FlightOutcome: Sendable, Equatable {
    public var xpGained: Int
    public var creditsDelta: Int
    public var leveledUpTo: Int?
    public var newAchievements: [String]
    public var medal: AwardMedal?
    public var score: Double?
    public var settlement: JobSettlement?
    /// Components that failed in flight on this flight (owned aircraft only).
    public var maintenanceFailures: [AircraftComponent] = []
    /// Discoveries made on this flight (already recorded in the career).
    public var bushDiscoveries: [BushDiscovery] = []
    /// Discoveries first made by this flight (catalogue ids).
    public var newDiscoveries: [String] = []
}

public enum CareerEngine {
    /// Applies one flight to the profile. Deterministic; rejects nothing (a bad report is sanitised, never trusted).
    @discardableResult
    public static func apply(_ raw: FlightReport, to state: inout CareerState,
                             challenge: Challenge? = nil, discoveriesReached: [String] = [],
                             catalog: [HangarAircraft] = Economy.catalog) -> FlightOutcome {
        let r = raw.sanitized()
        let levelBefore = state.level
        var xp = 0, credits = 0
        var medal: AwardMedal? = nil, score: Double? = nil, settlement: JobSettlement? = nil

        // --- base xp: time aloft, distance, landing ---
        xp += Int(r.durationS / 60) * 2 + Int(r.distanceM / 1000 / 5)
        if r.landed && !r.crashed {
            xp += 25
            if let s = r.touchdownSinkFPM, s < 120 { xp += 40 } else if let s = r.touchdownSinkFPM, s < 250 { xp += 15 }
        }
        if r.crashed { xp = xp / 4 }

        // --- kind-specific rewards ---
        switch r.kind {
        case .freeFlight: break
        case .job(let jobID):
            if let job = state.activeJob, job.id == jobID {
                let owned = state.ownedAircraft.contains(r.aircraftID)
                let rent = Economy.spec(r.aircraftID, in: catalog)?.rentalPerHour ?? 0
                let s = JobSettler.settle(job: job, report: r, owned: owned, rentalPerHour: rent)
                settlement = s
                credits += s.net
                if s.success { state.completedJobIDs.insert(job.id); xp += 80 + Int((job.distanceKm.isFinite ? min(max(job.distanceKm, 0), 20_000) : 0) / 4); state.stats.jobsCompleted += 1 } else { state.stats.jobsFailed += 1 }
                state.activeJob = nil
                if let route = state.activeAirlineRoute, route.id == job.id {
                    AirlineEngine.settle(report: r, route: route, career: &state.airline)
                    state.activeAirlineRoute = nil
                }
            }
        case .challenge:
            if let c = challenge, case .challenge(let cid) = r.kind, cid == c.id {
                var r = r
                if c.type == .landing && r.arrivalICAO != c.airportICAO { r.landed = false }
                let sc = c.score(r)
                let m = c.medal(for: r)
                score = sc; medal = m
                var rec = state.challenges[c.id] ?? ChallengeRecord(bestScore: 0, medal: .none, attempts: 0)
                rec.attempts += 1
                // Pay out only the improvement over the previous best medal, so a challenge can't be farmed.
                if m > rec.medal {
                    let prior = rec.medal
                    xp += m.xp - prior.xp
                    credits += m.credits - prior.credits
                    if m >= .gold && prior < .gold { state.stats.goldMedals += 1 }
                    rec.medal = m
                }
                rec.bestScore = max(rec.bestScore, sc)
                state.challenges[c.id] = rec
                state.stats.challengesPlayed += 1
                if m != .none, c.id.hasPrefix("daily-"), let day = Int(c.id.dropFirst(6)) { updateStreak(&state.stats, day: day) }
            }
        case .bush(let cid):
            if let c = state.activeBushContract, c.id == cid {
                let owned = state.ownedAircraft.contains(r.aircraftID)
                let rent = Economy.spec(r.aircraftID, in: catalog)?.rentalPerHour ?? 0
                let s = BushSettler.settle(contract: c, report: r, owned: owned, rentalPerHour: rent)
                settlement = s
                credits += s.net
                if s.success {
                    xp += 90 + Int((c.distanceKm.isFinite ? min(max(c.distanceKm, 0), 20_000) : 0) / 4)
                    state.stats.jobsCompleted += 1
                } else {
                    state.stats.jobsFailed += 1
                }
                state.activeBushContract = nil
            }
        case .mission(let id):
            score = r.rawScore
            if CareerState.validID(id) && r.missionSuccess && !r.crashed && r.durationS >= 15 && (state.completedMissions.contains(id) || state.completedMissions.count < 1_000) {
                let first = state.completedMissions.insert(id).inserted
                xp += first ? 250 : 40
                credits += first ? 1_500 : 150
                state.stats.missionsWon += 1
            }
        }

        // --- bush exploration: first landings, unpaved, deep bush, short field. Each is paid once. ---
        let found = BushExploration.discoveries(for: r, known: state.bushDiscoveries)
        for d in found {
            state.bushDiscoveries.insert(d.id)
            xp += d.xp
            credits += d.credits
        }

        // --- combat ---
        let paidKills = min(r.kills, 10)
        if paidKills > 0 { xp += paidKills * 60; credits += paidKills * 120 }

        // --- stats ---
        var st = state.stats
        st.flights += 1
        st.flightSeconds += r.durationS
        st.distanceKm += r.distanceM / 1000
        st.kills += r.kills
        st.aerobaticFigures += r.aerobaticFigures.count
        st.highestG = max(st.highestG, r.maxG)
        if Economy.spec(r.aircraftID, in: catalog) != nil { st.aircraftFlown.insert(r.aircraftID) }
        if r.crashed { st.crashes += 1 }
        if r.landed && !r.crashed {
            st.landings += 1
            if let s = r.touchdownSinkFPM, s < 120 { st.smoothLandings += 1 }
            if let icao = r.arrivalICAO, !icao.isEmpty, icao.count <= 8, st.airportsVisited.count < 5_000 { st.airportsVisited.insert(icao) }
        }
        if credits > 0 { st.creditsEarned += credits }

        // --- exploration: each landmark or scenic point pays out once, ever ---
        let newDisc = Discoveries.newIDs(reached: discoveriesReached, known: st.discoveries)
        for id in newDisc {
            if let d = Discoveries.byID[id] { xp += d.xp }
            st.discoveries.insert(id)
        }
        state.stats = st

        xp = max(0, xp)
        state.xp = min(state.xp + xp, CareerState.maxXP)
        state.credits = min(max(0, state.credits + credits), CareerState.maxCredits)

        let camp = state.claimCampaignRewards()
        xp += camp.xp; credits += camp.credits

        // --- level-up bonus, then achievements (which may add more xp) ---
        var newAch: [String] = []
        var settled = false
        while !settled {
            settled = true
            for a in AchievementCatalog.all where !state.unlockedAchievements.contains(a.id) && a.isUnlocked(state.stats) {
                state.unlockedAchievements.insert(a.id)
                state.xp += a.xp
                xp += a.xp
                newAch.append(a.id)
                settled = false
            }
        }
        let levelAfter = state.level
        if levelAfter > levelBefore {
            for l in (levelBefore + 1)...levelAfter { let b = Economy.levelUpCreditBonus(l); state.credits += b; credits += b }
        }

        state.xp = min(state.xp, CareerState.maxXP)
        state.credits = min(state.credits, CareerState.maxCredits)
        let failures = FlightWear.apply(r, to: &state)
        state.log.append(FlightLogEntry(report: r, xpGained: xp, creditsDelta: credits))
        if state.log.count > CareerState.maxLogEntries { state.log.removeFirst(state.log.count - CareerState.maxLogEntries) }

        return FlightOutcome(xpGained: xp, creditsDelta: credits, leveledUpTo: levelAfter > levelBefore ? levelAfter : nil,
                             newAchievements: newAch, medal: medal, score: score, settlement: settlement,
                             maintenanceFailures: failures, bushDiscoveries: found, newDiscoveries: newDisc)
    }

    static func updateStreak(_ s: inout CareerStats, day: Int) {
        if day <= s.lastDailyDay { return }
        s.dailyStreak = (day == s.lastDailyDay + 1) ? s.dailyStreak + 1 : 1
        s.lastDailyDay = day
        s.bestDailyStreak = max(s.bestDailyStreak, s.dailyStreak)
    }
}
