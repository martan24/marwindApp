import AudioToolbox
import AVFoundation
import Capacitor
import CoreLocation
import UIKit
import UserNotifications

/// Alarme de mouillage écran verrouillé. Tout se passe ici, sans dépendre de la page web, qu'iOS peut endormir :
/// - position GPS en arrière-plan ;
/// - son en catégorie « playback » : il sort même avec le bouton silencieux. Un son muet tourne pendant la
///   surveillance, car iOS peut refuser de démarrer un son quand l'appli est déjà en arrière-plan ;
/// - filet de sécurité : des notifications sonores sont programmées 2 min 30 plus loin et sans cesse repoussées.
///   Si iOS ou l'utilisateur ferme l'appli, plus personne ne les repousse et elles sonnent.
@objc(AnchorAlarmPlugin)
public class AnchorAlarmPlugin: CAPPlugin, CAPBridgedPlugin, CLLocationManagerDelegate {
    public let identifier = "AnchorAlarmPlugin"
    public let jsName = "AnchorAlarm"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "snooze", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "test", returnType: CAPPluginReturnPromise)
    ]

    private var logic: AnchorLogic?          // nil : pas de surveillance
    private var manager: CLLocationManager?
    private var timer: DispatchSourceTimer?
    private var keeper: AVAudioPlayer?, siren: AVAudioPlayer?
    private var playing = AnchorLogic.Alarm.none
    private var last: CLLocation?
    private var track: [[Double]] = []
    private var notifOK = false, batteryTold = false
    private var guardAt = Date.distantPast, noticeAt = Date.distantPast
    private var testRun = 0, testing = false
    private let center = UNUserNotificationCenter.current()
    private let guardIds = (0..<5).map { "marwind-ancre-secours-\($0)" }
    private let sirenFile = "marwind-ancre.wav"

    override public func load() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(audioChanged), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(audioChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(audioReset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        UIDevice.current.isBatteryMonitoringEnabled = true
        // Son des notifications de secours : iOS les cherche dans Library/Sounds (30 s au plus).
        if let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let dir = lib.appendingPathComponent("Sounds")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? AnchorAlarmPlugin.wav(.out, repeats: 24).write(to: dir.appendingPathComponent(sirenFile))
        }
    }

    // MARK: appels depuis la page

    @objc func start(_ call: CAPPluginCall) {
        guard let lat = call.getDouble("lat"), let lon = call.getDouble("lon"), let r = call.getDouble("radius"),
              lat.isFinite, lon.isFinite, r > 0 else { call.reject("Position ou rayon manquant"); return }
        let fresh = call.getBool("reset") ?? false
        DispatchQueue.main.async {
            let auth = (self.manager ?? CLLocationManager()).authorizationStatus
            if auth == .denied || auth == .restricted { self.halt(); call.reject("Position refusée", "LOCATION_DENIED"); return }
            if self.logic == nil || fresh {
                self.logic = AnchorLogic(lat: lat, lon: lon, radius: r, now: Date())
                self.track = []; self.batteryTold = false; self.noticeAt = .distantPast; self.guardAt = .distantPast
            } else { self.logic?.move(lat: lat, lon: lon, radius: r) }
            self.beginLocation()
            self.beginTimer()
            self.apply()
            self.center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
                DispatchQueue.main.async {
                    self.notifOK = ok; self.guardAt = .distantPast; self.pushGuard()
                    call.resolve(self.state())
                }
            }
        }
    }

    @objc func stop(_ call: CAPPluginCall) { DispatchQueue.main.async { self.halt(); call.resolve() } }

    @objc func snooze(_ call: CAPPluginCall) {
        let s = max(10, min(600, call.getDouble("seconds") ?? 120))
        DispatchQueue.main.async { self.logic?.snooze(seconds: s, now: Date()); self.apply(); call.resolve(self.state()) }
    }

    @objc func status(_ call: CAPPluginCall) {
        let full = call.getBool("track") ?? false
        DispatchQueue.main.async { var s = self.state(); if full { s["track"] = self.track }; call.resolve(s) }
    }

    /// Essai réel : après `delay` secondes (le temps de verrouiller), même son et même chemin que l'alarme.
    @objc func test(_ call: CAPPluginCall) {
        let delay = max(0, min(60, call.getDouble("delay") ?? 0))
        DispatchQueue.main.async {
            self.testRun += 1; let run = self.testRun
            self.testing = true; self.keepAwake()
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard run == self.testRun, self.playing == .none else { return }
                let ok = self.sound(.out)
                NSLog("Marwind ancre : essai, son=%@", ok ? "oui" : "non")
                DispatchQueue.main.asyncAfter(deadline: .now() + (delay > 0 ? 10 : 3)) {
                    guard run == self.testRun else { return }
                    self.testing = false; self.apply()
                    if self.logic == nil { self.silence() }
                }
            }
            call.resolve(self.state())
        }
    }

    private func state() -> [String: Any] {
        let s = AVAudioSession.sharedInstance()
        var o: [String: Any] = [
            "on": logic != nil, "alarm": logic?.alarm.rawValue ?? "",
            "sounding": siren?.isPlaying ?? false, "ready": keeper?.isPlaying ?? false,
            "volume": Double(s.outputVolume),
            "speaker": s.currentRoute.outputs.contains { $0.portType == .builtInSpeaker },
            "notifications": notifOK,
            "precise": manager.map { $0.accuracyAuthorization == .fullAccuracy } ?? true
        ]
        if let l = last, let g = logic {
            o["lat"] = l.coordinate.latitude; o["lon"] = l.coordinate.longitude; o["acc"] = l.horizontalAccuracy
            o["ageMs"] = Date().timeIntervalSince(l.timestamp) * 1000
            if let d = g.distance { o["dist"] = d }
        }
        return o
    }

    // MARK: surveillance

    private func beginLocation() {
        if manager == nil {
            let m = CLLocationManager(); m.delegate = self
            m.desiredAccuracy = kCLLocationAccuracyBest; m.distanceFilter = kCLDistanceFilterNone
            m.activityType = .otherNavigation; m.pausesLocationUpdatesAutomatically = false
            m.allowsBackgroundLocationUpdates = true; m.showsBackgroundLocationIndicator = true
            manager = m
        }
        if manager?.authorizationStatus == .notDetermined { manager?.requestWhenInUseAuthorization() }
        manager?.startUpdatingLocation()
    }

    private func beginTimer() {
        if timer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); timer = t
    }

    private func tick() {
        guard logic != nil else { return }
        let now = Date()
        logic?.tick(now: now)
        // GPS muet depuis 30 s : on relance la demande, appli à l'écran seulement. En arrière-plan, iOS refuserait
        // la relance (autorisation « Lorsque l'app est active ») et la position ne reviendrait plus jamais.
        if UIApplication.shared.applicationState == .active, let l = logic, now.timeIntervalSince(l.lastFix) > 30, Int(now.timeIntervalSince1970) % 10 < 2 {
            manager?.stopUpdatingLocation(); manager?.startUpdatingLocation()
        }
        apply(); pushGuard()
        let d = UIDevice.current
        if !batteryTold, d.batteryState == .unplugged, d.batteryLevel >= 0, d.batteryLevel <= 0.15 {
            batteryTold = true
            notify("marwind-ancre-batterie", "Batterie faible", "Branchez l'iPhone : s'il s'éteint, l'ancre n'est plus surveillée.", sound: true)
        }
    }

    public func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard logic != nil, let l = locations.last, abs(l.timestamp.timeIntervalSinceNow) < 15 else { return }
        last = l
        logic?.fix(lat: l.coordinate.latitude, lon: l.coordinate.longitude, accuracy: l.horizontalAccuracy, now: Date())
        let p = [l.coordinate.latitude, l.coordinate.longitude]
        if track.last.map({ AnchorLogic.meters($0[0], $0[1], p[0], p[1]) > 2 }) ?? true {
            track.append(p); if track.count > 300 { track.removeFirst() }
        }
        apply()
    }

    // Erreur passagère ou autorisation retirée : l'absence de position déclenche l'alarme « GPS perdu ».
    public func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}

    public func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        if logic != nil, m.authorizationStatus == .authorizedWhenInUse || m.authorizationStatus == .authorizedAlways { m.startUpdatingLocation() }
    }

    /// Met le son en accord avec la décision ; rappelé toutes les 2 s, donc rattrape un son coupé (appel, Siri…).
    private func apply() {
        guard let l = logic else { return }
        let before = playing
        if l.alarm == .none {
            if !testing { if playing != .none { siren?.stop(); siren = nil; playing = .none; clearNotices() }; keepAwake() }
        } else {
            testing = false
            let ok = sound(l.alarm)
            if before != l.alarm { noticeAt = .distantPast; NSLog("Marwind ancre : alarme %@, son=%@", l.alarm.rawValue, ok ? "oui" : "non") }
            // Si le son est refusé (appel en cours), la notification sonne à sa place.
            if Date().timeIntervalSince(noticeAt) > (ok ? 60 : 20) {
                noticeAt = Date()
                if l.alarm == .out {
                    notify("marwind-ancre-alarme", "⚓ L'ancre chasse !", "Bateau à \(Int(l.distance ?? 0)) m de l'ancre, cercle de \(Int(l.radius)) m. Allez vérifier.", sound: !ok)
                } else {
                    notify("marwind-ancre-alarme", "📡 Signal GPS perdu", "Position inconnue depuis plus d'une minute. Vérifiez le mouillage.", sound: !ok)
                }
            }
        }
        if before != playing { notifyListeners("change", data: state()) }
    }

    private func halt() {
        logic = nil; last = nil; testing = false; testRun += 1
        timer?.cancel(); timer = nil
        manager?.stopUpdatingLocation(); manager?.delegate = nil; manager = nil
        center.removePendingNotificationRequests(withIdentifiers: guardIds)
        center.removeDeliveredNotifications(withIdentifiers: guardIds)
        clearNotices(); silence()
    }

    // MARK: son

    private func session(_ options: AVAudioSession.CategoryOptions) {
        let s = AVAudioSession.sharedInstance()
        do {
            if s.category != .playback || s.categoryOptions != options { try s.setCategory(.playback, mode: .default, options: options) }
            try s.setActive(true)
        } catch { NSLog("Marwind ancre : session audio, %@", error.localizedDescription) }
    }

    private func keepAwake() {
        if keeper?.isPlaying == true { return }
        session([.mixWithOthers])
        if keeper == nil { keeper = try? AVAudioPlayer(data: AnchorAlarmPlugin.wav(.none, repeats: 1)); keeper?.numberOfLoops = -1 }
        keeper?.play()
    }

    @discardableResult private func sound(_ kind: AnchorLogic.Alarm) -> Bool {
        if playing != kind || siren == nil {
            siren?.stop(); siren = try? AVAudioPlayer(data: AnchorAlarmPlugin.wav(kind, repeats: 1)); siren?.numberOfLoops = -1; siren?.volume = 1
            playing = kind
        }
        if siren?.isPlaying != true { session([.duckOthers]); siren?.play() }
        if keeper?.isPlaying != true { keeper?.play() }
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        return siren?.isPlaying ?? false
    }

    private func silence() {
        siren?.stop(); siren = nil; keeper?.stop(); keeper = nil; playing = .none
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @objc private func audioChanged() { DispatchQueue.main.async { self.apply() } }
    @objc private func audioReset() { DispatchQueue.main.async { self.siren = nil; self.keeper = nil; self.apply() } }

    /// Son fabriqué ici (WAV 16 bits mono) : sirène à deux tons, double bip grave (GPS) ou une seconde muette.
    static func wav(_ kind: AnchorLogic.Alarm, repeats: Int) -> Data {
        let rate = 22050.0
        let notes: [(Double, Double)]   // (fréquence, durée) ; 0 = silence
        switch kind {
        case .out: notes = [(1046, 0.18), (0, 0.04), (784, 0.18), (0, 0.04), (1046, 0.18), (0, 0.04), (784, 0.18), (0, 0.36)]
        case .gps: notes = [(520, 0.35), (0, 0.25), (520, 0.35), (0, 2.05)]
        case .none: notes = [(0, 1)]
        }
        var pcm = Data()
        for _ in 0..<repeats { for (f, d) in notes {
            let n = Int(rate * d)
            for i in 0..<n {
                let edge = min(1, Double(min(i, n - i)) / 60)
                let v = f == 0 ? 0 : (sin(2 * .pi * f * Double(i) / rate) >= 0 ? 0.95 : -0.95) * edge
                withUnsafeBytes(of: Int16(v * 32767).littleEndian) { pcm.append(contentsOf: $0) }
            }
        } }
        var h = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { h.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { h.append(contentsOf: $0) } }
        h.append(contentsOf: Array("RIFF".utf8)); u32(36 + pcm.count); h.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(Int(rate)); u32(Int(rate) * 2); u16(2); u16(16)
        h.append(contentsOf: Array("data".utf8)); u32(pcm.count)
        return h + pcm
    }

    // MARK: notifications

    private func notify(_ id: String, _ title: String, _ body: String, sound: Bool, after: Double? = nil) {
        let c = UNMutableNotificationContent(); c.title = title; c.body = body
        if sound { c.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: sirenFile)) }
        c.interruptionLevel = .timeSensitive
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: after.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }))
    }

    private func pushGuard() {
        guard logic != nil, notifOK, Date().timeIntervalSince(guardAt) > 30 else { return }
        guardAt = Date()
        // Même identifiant : chaque ajout remplace le précédent, il n'y a jamais de trou.
        for (i, id) in guardIds.enumerated() {
            notify(id, "⚓ Surveillance de l'ancre arrêtée", "Marwind a été fermé. Rouvrez l'appli et vérifiez le mouillage.", sound: true, after: 150 + Double(i) * 45)
        }
    }

    private func clearNotices() {
        center.removeDeliveredNotifications(withIdentifiers: ["marwind-ancre-alarme"])
    }
}
