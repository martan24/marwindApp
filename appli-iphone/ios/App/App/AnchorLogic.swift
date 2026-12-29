import Foundation

/// Décision d'alarme de mouillage, sans aucune dépendance à iOS (testable seule : voir appli-iphone/tests).
/// Reçoit les positions GPS et l'heure ; dit s'il faut sonner et pourquoi.
struct AnchorLogic {
    enum Alarm: String { case none = "", out = "out", gps = "gps" }

    var lat = 0.0, lon = 0.0, radius = 40.0
    private(set) var alarm = Alarm.none
    private(set) var distance: Double?
    private(set) var lastFix: Date          // dernière position exploitable
    private var outCount = 0, outSince: Date?, inSince: Date?
    private var snoozeUntil = Date.distantPast

    static let gpsTimeout = 60.0            // s sans position exploitable
    static let outFixes = 3, outSeconds = 4.0   // évite un saut GPS isolé
    static let backSeconds = 15.0           // dans le cercle depuis ce délai : l'alarme s'arrête

    init(lat: Double, lon: Double, radius: Double, now: Date) {
        self.lat = lat; self.lon = lon; self.radius = radius; lastFix = now
    }

    /// Le cercle a bougé ou changé de taille : on repart d'un comptage neuf, sans couper une alarme en cours.
    mutating func move(lat: Double, lon: Double, radius: Double) {
        if self.lat == lat && self.lon == lon && self.radius == radius { return }
        self.lat = lat; self.lon = lon; self.radius = radius
        outCount = 0; outSince = nil; inSince = nil
    }

    mutating func fix(lat: Double, lon: Double, accuracy: Double, now: Date) {
        // Une position trop imprécise ne dit rien : si cela dure, l'alarme « GPS perdu » prend le relais.
        guard accuracy >= 0, accuracy <= max(50, radius) else { return }
        lastFix = now
        let d = AnchorLogic.meters(self.lat, self.lon, lat, lon); distance = d
        if d > radius { outCount += 1; if outSince == nil { outSince = now }; inSince = nil }
        else { outCount = 0; outSince = nil; if inSince == nil { inSince = now } }
        evaluate(now)
    }

    mutating func tick(now: Date) { evaluate(now) }

    mutating func snooze(seconds: Double, now: Date) { snoozeUntil = now.addingTimeInterval(seconds); alarm = .none }

    private mutating func evaluate(_ now: Date) {
        if now < snoozeUntil { alarm = .none; return }
        if let s = outSince, outCount >= AnchorLogic.outFixes, now.timeIntervalSince(s) >= AnchorLogic.outSeconds { alarm = .out; return }
        if alarm == .out {
            // Reste active tant que le bateau n'est pas revenu durablement, même si le GPS se perd entre-temps.
            if let s = inSince, now.timeIntervalSince(s) >= AnchorLogic.backSeconds { alarm = .none } else { return }
        }
        alarm = now.timeIntervalSince(lastFix) > AnchorLogic.gpsTimeout ? .gps : .none
    }

    static func meters(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
        let k = Double.pi / 180, s1 = sin((c - a) * k / 2), s2 = sin((d - b) * k / 2)
        let h = s1 * s1 + cos(a * k) * cos(c * k) * s2 * s2
        return 2 * 6371008.8 * asin(min(1, sqrt(h)))
    }
}
