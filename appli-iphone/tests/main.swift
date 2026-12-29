// swiftc ../ios/App/App/AnchorLogic.swift main.swift -o /tmp/ancre && /tmp/ancre
import Foundation
let t0 = Date(timeIntervalSince1970: 1_800_000_000), A = (48.0, -4.0)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
func north(_ m: Double) -> Double { A.0 + m / 111195 }
func new() -> AnchorLogic { AnchorLogic(lat: A.0, lon: A.1, radius: 40, now: t0) }
var bad = 0
func check(_ n: String, _ ok: Bool) { print(ok ? "ok   " : "ÉCHEC", n); if !ok { bad += 1 } }

var l = new()
for s in 1...600 { l.fix(lat: north(Double(s % 38)), lon: A.1, accuracy: 6, now: at(Double(s))) }
check("dans le cercle 10 min : silence", l.alarm == .none)
l.fix(lat: north(90), lon: A.1, accuracy: 6, now: at(601)); l.fix(lat: north(10), lon: A.1, accuracy: 6, now: at(602))
check("un saut GPS isolé : silence", l.alarm == .none)
var first = 0.0
for s in 603...620 { l.fix(lat: north(60), lon: A.1, accuracy: 6, now: at(Double(s))); if l.alarm == .out && first == 0 { first = Double(s) } }
check("sortie du cercle : alarme en moins de 6 s", first > 0 && first - 603 <= 6)
l.snooze(seconds: 120, now: at(620)); l.tick(now: at(700)); check("coupée 2 min : silence", l.alarm == .none)
l.fix(lat: north(60), lon: A.1, accuracy: 6, now: at(741)); check("toujours dehors après 2 min : resonne", l.alarm == .out)
l.fix(lat: north(20), lon: A.1, accuracy: 6, now: at(742)); check("retour bref : sonne encore", l.alarm == .out)
l.fix(lat: north(20), lon: A.1, accuracy: 6, now: at(758)); check("retour durable : s'arrête", l.alarm == .none)
l.tick(now: at(815)); check("57 s sans GPS : silence", l.alarm == .none)
l.tick(now: at(820)); check("plus de 60 s sans GPS : alarme GPS", l.alarm == .gps)
l.fix(lat: north(20), lon: A.1, accuracy: 300, now: at(822)); check("position à 300 m près : ne rassure pas", l.alarm == .gps)
l.fix(lat: north(20), lon: A.1, accuracy: 8, now: at(824)); check("GPS revenu : s'arrête", l.alarm == .none)
l = new(); for s in 1...8 { l.fix(lat: north(70), lon: A.1, accuracy: 6, now: at(Double(s))) }
l.tick(now: at(200)); check("chasse puis GPS perdu : l'alarme d'ancre continue", l.alarm == .out)
l.move(lat: A.0, lon: A.1, radius: 100); for s in 201...220 { l.fix(lat: north(70), lon: A.1, accuracy: 6, now: at(Double(s))) }
check("rayon agrandi : s'arrête", l.alarm == .none)
print(bad == 0 ? "TOUT BON" : "\(bad) échec(s)"); exit(bad == 0 ? 0 : 1)
