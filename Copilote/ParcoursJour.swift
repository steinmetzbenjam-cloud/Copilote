import SwiftUI
import MapKit
import CoreLocation

// MARK: - Soleil

/// Position du soleil (algorithme de la NOAA, à une minute près) : sa hauteur au-dessus de l'horizon.
enum Soleil {
    private static func rad(_ d: Double) -> Double { d * .pi / 180 }
    private static func deg(_ r: Double) -> Double { r * 180 / .pi }

    /// Déclinaison du soleil (radians) et équation du temps (minutes) à cet instant.
    private static func elements(_ date: Date) -> (declinaison: Double, equation: Double) {
        let jd = date.timeIntervalSince1970 / 86_400 + 2_440_587.5
        let t = (jd - 2_451_545) / 36_525
        let l0 = (280.46646 + t * (36_000.76983 + t * 0.0003032)).truncatingRemainder(dividingBy: 360)
        let m = 357.52911 + t * (35_999.05029 - 0.0001537 * t)
        let e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let c = sin(rad(m)) * (1.914602 - t * (0.004817 + 0.000014 * t))
            + sin(rad(2 * m)) * (0.019993 - 0.000101 * t) + sin(rad(3 * m)) * 0.000289
        let omega = 125.04 - 1934.136 * t
        let lambda = l0 + c - 0.00569 - 0.00478 * sin(rad(omega))
        let eps0 = 23 + (26 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60) / 60
        let eps = eps0 + 0.00256 * cos(rad(omega))
        let declinaison = asin(sin(rad(eps)) * sin(rad(lambda)))
        let y = pow(tan(rad(eps) / 2), 2)
        let equation = 4 * deg(y * sin(2 * rad(l0)) - 2 * e * sin(rad(m)) + 4 * e * y * sin(rad(m)) * cos(2 * rad(l0))
                               - 0.5 * y * y * sin(4 * rad(l0)) - 1.25 * e * e * sin(2 * rad(m)))
        return (declinaison, equation)
    }

    private static func minutesUTC(_ date: Date) -> Double {
        let s = date.timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400)
        return (s < 0 ? s + 86_400 : s) / 60
    }

    /// Hauteur du soleil au-dessus de l'horizon, en degrés (négative la nuit).
    static func hauteur(_ date: Date, _ c: CLLocationCoordinate2D) -> Double {
        let (declinaison, equation) = elements(date)
        let solaire = minutesUTC(date) + equation + 4 * c.longitude
        let angle = rad(solaire / 4 - 180)
        let lat = rad(c.latitude)
        let cosZ = sin(lat) * sin(declinaison) + cos(lat) * cos(declinaison) * cos(angle)
        return 90 - deg(acos(min(max(cosZ, -1), 1)))
    }

    /// Couleurs du ciel (haut, bas) selon la hauteur du soleil, de la nuit au plein jour en passant par l'aube.
    static func couleursCiel(hauteur: Double, gris: Double) -> (haut: Color, bas: Color) {
        typealias RVB = (Double, Double, Double)
        let reperes: [(Double, RVB, RVB)] = [
            (-18, (0.03, 0.04, 0.12), (0.06, 0.08, 0.20)),
            (-10, (0.07, 0.09, 0.25), (0.20, 0.18, 0.38)),
            (-4, (0.16, 0.20, 0.45), (0.72, 0.42, 0.40)),
            (0, (0.27, 0.37, 0.66), (0.97, 0.60, 0.36)),
            (6, (0.24, 0.47, 0.82), (0.92, 0.78, 0.58)),
            (15, (0.22, 0.46, 0.80), (0.46, 0.67, 0.93)),
        ]
        func melange(_ a: RVB, _ b: RVB, _ f: Double) -> RVB { (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f) }
        var haut = reperes.first!.1, bas = reperes.first!.2
        if hauteur >= reperes.last!.0 {
            haut = reperes.last!.1; bas = reperes.last!.2
        } else if let i = reperes.indices.dropLast().first(where: { hauteur >= reperes[$0].0 && hauteur < reperes[$0 + 1].0 }) {
            let f = (hauteur - reperes[i].0) / (reperes[i + 1].0 - reperes[i].0)
            haut = melange(reperes[i].1, reperes[i + 1].1, f)
            bas = melange(reperes[i].2, reperes[i + 1].2, f)
        }
        // Par temps couvert, le ciel tourne au gris (de même luminosité).
        func griser(_ c: RVB) -> Color {
            let l = 0.3 * c.0 + 0.59 * c.1 + 0.11 * c.2
            let g = melange(c, (l * 1.05, l * 1.07, l * 1.12), gris)
            return Color(red: g.0, green: g.1, blue: g.2)
        }
        return (griser(haut), griser(bas))
    }
}

// MARK: - Météo heure par heure

struct MeteoHeure: Codable, Equatable {
    var date: Date
    var code: Int
    var temperature: Double

    private var jour: MeteoJour { MeteoJour(date: date, tMin: temperature, tMax: temperature, code: code) }
    var symbole: String { jour.symbole }
    var libelle: String { jour.libelle }

    /// Part de gris dans le ciel.
    var gris: Double {
        switch code {
        case 0: 0
        case 1, 2: 0.15
        case 3: 0.55
        case 45, 48: 0.6
        case 51...57, 71...77, 85, 86: 0.5
        case 61...67, 80...82: 0.65
        case 95...99: 0.75
        default: 0.4
        }
    }
}

/// Météo heure par heure d'une journée (Open-Meteo, prévisions et jours passés), gardée pour le hors-ligne.
@MainActor @Observable
final class MeteoHoraire {
    static let shared = MeteoHoraire()
    private(set) var heures: [String: [MeteoHeure]] = [:]
    private var enCours: Set<String> = []

    /// Le lieu arrondi au centième de degré (un kilomètre environ) : la même maille du modèle météo
    /// que la météo du jour demandée au même endroit.
    nonisolated static func lieu(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: (c.latitude * 100).rounded() / 100, longitude: (c.longitude * 100).rounded() / 100)
    }

    private static func jourTexte(_ jour: Date, decalage: Int = 0) -> String {
        let cal = Calendar.current
        let d = cal.date(byAdding: .day, value: decalage, to: jour) ?? jour
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func cle(_ c: CLLocationCoordinate2D, _ jour: Date) -> String {
        let l = lieu(c)
        return String(format: "%.2f,%.2f|", l.latitude, l.longitude) + jourTexte(jour)
    }

    func liste(_ c: CLLocationCoordinate2D, jour: Date) -> [MeteoHeure] {
        let cle = Self.cle(c, jour)
        if let v = heures[cle] { return v }
        if let d = UserDefaults.standard.data(forKey: "meteoHeures-\(cle)"), let v = try? JSONDecoder().decode([MeteoHeure].self, from: d) {
            heures[cle] = v
            return v
        }
        return []
    }

    func charger(_ c: CLLocationCoordinate2D, jour: Date) async {
        let cle = Self.cle(c, jour)
        guard !enCours.contains(cle) else { return }
        if !liste(c, jour: jour).isEmpty, !Self.aRedemander(jour, chargeLe: UserDefaults.standard.object(forKey: "meteoHeuresDate-\(cle)") as? Date) {
            return
        }
        enCours.insert(cle)
        defer { enCours.remove(cle) }
        let l = Self.lieu(c)
        // Au-delà de trois mois, l'archive (relevés) ; sinon les prévisions, qui donnent aussi le temps des jours passés.
        let ancien = jour < Date.now.addingTimeInterval(-86_400 * 80)
        var composants = URLComponents(string: ancien ? "https://archive-api.open-meteo.com/v1/archive" : "https://api.open-meteo.com/v1/forecast")!
        // La veille et le lendemain aussi : la journée locale déborde sur deux jours en temps universel.
        composants.queryItems = [
            URLQueryItem(name: "latitude", value: String(l.latitude)),
            URLQueryItem(name: "longitude", value: String(l.longitude)),
            URLQueryItem(name: "hourly", value: "weather_code,temperature_2m"),
            URLQueryItem(name: "timezone", value: "GMT"),
            URLQueryItem(name: "start_date", value: Self.jourTexte(jour, decalage: -1)),
            URLQueryItem(name: "end_date", value: Self.jourTexte(jour, decalage: 1)),
        ]
        guard let url = composants.url,
              let (donnees, reponse) = try? await URLSession.shared.data(from: url),
              (reponse as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: donnees) as? [String: Any],
              let h = json["hourly"] as? [String: Any],
              let temps = h["time"] as? [String], let codes = h["weather_code"] as? [Any] else { return }
        let temperatures = h["temperature_2m"] as? [Any] ?? []
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd'T'HH:mm"
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        var liste: [MeteoHeure] = []
        for (i, texte) in temps.enumerated() {
            guard i < codes.count, let date = format.date(from: texte), let code = (codes[i] as? NSNumber)?.intValue else { continue }
            let t = i < temperatures.count ? (temperatures[i] as? NSNumber)?.doubleValue ?? .nan : .nan
            liste.append(MeteoHeure(date: date, code: code, temperature: t))
        }
        guard !liste.isEmpty else { return }
        heures[cle] = liste
        if let d = try? JSONEncoder().encode(liste) {
            UserDefaults.standard.set(d, forKey: "meteoHeures-\(cle)")
            UserDefaults.standard.set(Date.now, forKey: "meteoHeuresDate-\(cle)")
        }
    }

    /// Ce qu'on a gardé n'est qu'une prévision tant qu'il a été chargé avant la fin de la journée (lendemain compris,
    /// pour les fuseaux en avance) : on le redemande, au plus toutes les trois heures, jusqu'à avoir le temps qu'il a fait.
    /// Rien à redemander pour un jour trop lointain (pas encore de prévision).
    private static func aRedemander(_ jour: Date, chargeLe: Date?) -> Bool {
        guard jour < Date.now.addingTimeInterval(86_400 * 16) else { return false }
        guard let chargeLe else { return true }
        let finDuJour = Calendar.current.date(byAdding: .day, value: 2, to: Calendar.current.startOfDay(for: jour)) ?? jour
        return chargeLe < finDuJour && Date.now.timeIntervalSince(chargeLe) > 3 * 3600
    }

    /// Le temps qu'il fait à cet instant (l'heure commencée).
    static func a(_ instant: Date, dans liste: [MeteoHeure]) -> MeteoHeure? {
        liste.last { $0.date <= instant } ?? liste.first
    }
}

// MARK: - Parcours d'une journée

/// Le déroulé d'une journée, minute par minute : où l'on est, en quoi l'on se déplace. Les horaires sont ceux du Timing
/// (heure locale du lieu visité, en minutes depuis minuit).
struct ParcoursJour {
    enum Genre { case hotel, etape, extremite }

    struct Arret: Identifiable {
        let id: String
        let titre: String
        let detail: String
        let symbole: String
        let genre: Genre
        let rang: Int?
        let coordonnee: CLLocationCoordinate2D
        /// Horaires affichés : arrivée et départ (nil : ne s'affiche pas, comme l'arrivée à l'hôtel du matin).
        var heureArrivee: Double?
        var heureDepart: Double?
        var sous: [SousArret] = []
        /// Où arrive le trajet qui mène à l'arrêt : sa première sous-étape s'il en a, sinon l'arrêt lui-même.
        var entree: CLLocationCoordinate2D { sous.first?.coordonnee ?? coordonnee }
        /// D'où part le trajet vers l'arrêt suivant : sa dernière sous-étape s'il en a, sinon l'arrêt lui-même.
        var sortie: CLLocationCoordinate2D { sous.last?.coordonnee ?? coordonnee }
        /// Les sous-étapes apparaissent quand l'icône approche de l'étape, et disparaissent quand elle l'a quittée.
        var visibleDe: Double = 0
        var visibleA: Double = 0
        /// Transport vers l'arrêt suivant.
        var modeSuivant: ModeTransport?
        var images = Images()
        /// Les photos s'affichent de la moitié du trajet qui y mène à la moitié du trajet suivant.
        var imagesDe: Double = 0
        var imagesA: Double = 0
    }

    struct SousArret: Identifiable {
        let id: String
        let titre: String
        let rang: Int
        let coordonnee: CLLocationCoordinate2D
        var images = Images()
    }

    /// Les images d'une étape : son album ; s'il est vide, les photos Google de son lieu (enregistrées, sinon celle en ligne).
    struct Images {
        var documents: [Document] = []
        var url: URL?
        var vide: Bool { documents.isEmpty && url == nil }

        init() {}

        @MainActor init(_ etape: Etape) {
            let album = etape.album
            documents = album.isEmpty ? etape.photosDuLieu.sorted { $0.nom < $1.nom } : album
            url = album.isEmpty ? etape.photoURL.flatMap(URL.init) : nil
        }
    }

    struct Morceau {
        var debut: Double
        var fin: Double
        var points: [CLLocationCoordinate2D]
        var cumul: [Double] = []
        var mode: ModeTransport?
        /// Trajet entre deux arrêts.
        var trajet = false
        /// Trajet entre deux sous-étapes (ou vers la première).
        var trajetSous = false
        /// L'arrêt où l'on est ; pendant un trajet, celui d'où l'on part.
        var arret: Int
        var sousArret: Int?

        var bouge: Bool { trajet || trajetSous }
    }

    var debut: Double
    var fin: Double
    var arrets: [Arret]
    var morceaux: [Morceau]
    /// Itinéraires à demander à Plans (le tracé s'affine quand ils arrivent).
    var aCharger: [(CLLocationCoordinate2D, CLLocationCoordinate2D, ModeTransport)] = []

    /// Durée de la lecture : de 5 à 20 secondes selon le nombre d'étapes.
    var secondes: Double {
        let n = arrets.count + arrets.reduce(0) { $0 + $1.sous.count }
        return min(20, max(5, 2 + 2.5 * Double(n)))
    }
    /// Minutes de la journée par seconde de lecture.
    var vitesse: Double { (fin - debut) / secondes }

    /// Les lieux où demander la météo, faute de lieu pour la journée (un par étape).
    var lieuxMeteo: [CLLocationCoordinate2D] {
        var vus: Set<String> = []
        return arrets.compactMap { a in
            let l = MeteoHoraire.lieu(a.coordonnee)
            return vus.insert("\(l.latitude),\(l.longitude)").inserted ? l : nil
        }
    }

    // MARK: Position à une heure donnée

    func indice(a t: Double) -> Int {
        guard !morceaux.isEmpty else { return 0 }
        if let i = morceaux.firstIndex(where: { t < $0.fin && $0.fin > $0.debut }) { return i }
        return morceaux.count - 1
    }

    private static func avancement(_ m: Morceau, _ t: Double) -> Double {
        m.fin > m.debut ? min(max((t - m.debut) / (m.fin - m.debut), 0), 1) : 1
    }

    func position(a t: Double) -> CLLocationCoordinate2D? {
        guard !morceaux.isEmpty else { return nil }
        let m = morceaux[indice(a: t)]
        return Self.point(m, Self.avancement(m, t))
    }

    /// Le point situé à cette part (0…1) du tracé d'un morceau.
    private static func point(_ m: Morceau, _ f: Double) -> CLLocationCoordinate2D {
        guard m.points.count > 1, let total = m.cumul.last, total > 0 else { return m.points.first ?? CLLocationCoordinate2D() }
        let d = f * total
        let i = max(1, m.cumul.firstIndex { $0 >= d } ?? m.cumul.count - 1)
        let a = m.points[i - 1], b = m.points[i]
        let l = m.cumul[i] - m.cumul[i - 1]
        let g = l > 0 ? (d - m.cumul[i - 1]) / l : 1
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * g,
                                      longitude: a.longitude + (b.longitude - a.longitude) * g)
    }

    /// L'aspect de l'icône : le transport du dernier trajet commencé (avant le premier, celui du premier). Nil : un point.
    func mode(a t: Double) -> ModeTransport? {
        let i = indice(a: t)
        if let m = morceaux[...i].last(where: { $0.bouge && $0.debut <= t }) { return m.mode }
        return morceaux.first { $0.bouge }?.mode
    }

    /// Place dans la liste des arrêts, en continu : 2 à l'arrêt n° 2, 2,5 à mi-chemin entre le 2 et le 3.
    func curseur(a t: Double) -> Double {
        guard !morceaux.isEmpty else { return 0 }
        let m = morceaux[indice(a: t)]
        return Double(m.arret) + (m.trajet ? Self.avancement(m, t) : 0)
    }

    /// La sous-étape où l'on se trouve (ou vers laquelle on va).
    func sousArret(a t: Double) -> (arret: Int, sous: Int)? {
        guard !morceaux.isEmpty else { return nil }
        let m = morceaux[indice(a: t)]
        return m.sousArret.map { (m.arret, $0) }
    }

    func sousEtapesVisibles(_ arret: Arret, a t: Double) -> Bool {
        !arret.sous.isEmpty && t >= arret.visibleDe && t <= arret.visibleA
    }

    /// Les morceaux déjà parcourus en entier à cette heure.
    func finis(a t: Double) -> [Int] {
        morceaux.indices.filter { i in
            let m = morceaux[i]
            return m.bouge && m.debut <= t && m.points.count > 1 && Self.avancement(m, t) >= 1
        }
    }

    /// Le tracé du trajet en cours, de son départ jusqu'à l'icône.
    func traceEnCours(a t: Double) -> [CLLocationCoordinate2D]? {
        guard let m = morceaux.first(where: { $0.bouge && $0.debut <= t && $0.points.count > 1 && Self.avancement($0, t) < 1 })
        else { return nil }
        let f = Self.avancement(m, t)
        let d = f * (m.cumul.last ?? 0)
        var points = zip(m.points, m.cumul).prefix { $0.1 < d }.map(\.0)
        points.append(Self.point(m, f))
        return points.count > 1 ? points : nil
    }

    /// Les deux parcours ont le même tracé pour le morceau en cours : on peut passer de l'un à l'autre sans à-coup.
    static func memeTrace(_ a: ParcoursJour, _ b: ParcoursJour, a t: Double) -> Bool {
        guard a.morceaux.count == b.morceaux.count, !a.morceaux.isEmpty else { return false }
        let i = a.indice(a: t)
        let x = a.morceaux[i].points, y = b.morceaux[i].points
        return x.count == y.count && x.first?.latitude == y.first?.latitude && x.last?.longitude == y.last?.longitude
            && x.dropFirst(x.count / 2).first?.latitude == y.dropFirst(y.count / 2).first?.latitude
    }

    /// Les tracés déjà parcourus à cette heure (le dernier en partie).
    func parcouru(a t: Double) -> [[CLLocationCoordinate2D]] {
        morceaux.compactMap { m in
            guard m.bouge, m.debut <= t, m.points.count > 1 else { return nil }
            let f = Self.avancement(m, t)
            if f >= 1 { return m.points }
            let d = f * (m.cumul.last ?? 0)
            var points = zip(m.points, m.cumul).prefix { $0.1 < d }.map(\.0)
            points.append(Self.point(m, f))
            return points.count > 1 ? points : nil
        }
    }

    // MARK: Construction

    /// Distance « à plat » entre deux points (degrés, longitude corrigée de la latitude) : suffit pour avancer à vitesse régulière.
    private static func cumul(_ points: [CLLocationCoordinate2D]) -> [Double] {
        var r: [Double] = [0]
        for i in points.indices.dropFirst() {
            let a = points[i - 1], b = points[i]
            let k = cos((a.latitude + b.latitude) / 2 * .pi / 180)
            let dx = (b.longitude - a.longitude) * k, dy = b.latitude - a.latitude
            r.append(r[i - 1] + (dx * dx + dy * dy).squareRoot())
        }
        return r
    }

    /// Le tracé d'un trajet, comme sur la carte du voyage : itinéraire enregistré ou calculé, arc pour un vol, sinon ligne droite.
    @MainActor static func trace(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Transport?) -> [CLLocationCoordinate2D] {
        guard let t else { return [a, b] }
        var points: [CLLocationCoordinate2D]
        switch t.mode {
        case .avion: points = Itineraires.arc(a, b)
        case .voiture, .pied, .velo: points = t.itineraireGoogle(a, b)?.points ?? Itineraires.shared.trajet(a, b, t.mode)?.points ?? []
        case .bateau: points = Itineraires.shared.trajet(a, b, .bateau)?.points ?? []
        case .commun: points = t.itineraireCommun?.etapes.flatMap { PolylineGoogle.decoder($0.trace) } ?? []
        }
        if points.count < 2 { return [a, b] }
        return [a] + points + [b]
    }

    /// L'heure locale `minutes` de ce jour (jour du calendrier de l'app), dans le fuseau `zone`.
    static func instant(_ jour: Date, _ minutes: Double, zone: TimeZone) -> Date {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: jour)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let minuit = cal.date(from: DateComponents(year: c.year, month: c.month, day: c.day)) ?? jour
        return minuit.addingTimeInterval(minutes * 60)
    }

    @MainActor static func calculer(voyage: Voyage, jour: Date) -> ParcoursJour? {
        typealias Bloc = TimingView.Bloc
        let blocs = TimingView(voyage: voyage).blocs(du: jour).sorted { $0.debut < $1.debut }
        let transports = blocs.filter { $0.genre == .transport }
        let matins = blocs.filter { $0.genre == .hotelMatin }
        let matin = matins.first { b in transports.contains { $0.extremite == nil && $0.etape === b.etape } } ?? matins.first
        // Les étapes dans l'ordre de l'itinéraire (celui du Programme), même quand leurs heures ne le suivent pas.
        let ordre = voyage.etapes(du: jour)
        let etapes = blocs.filter { $0.genre == .etape }.sorted { b1, b2 in
            (ordre.firstIndex { $0 === b1.etape } ?? .max, b1.debut) < (ordre.firstIndex { $0 === b2.etape } ?? .max, b2.debut)
        }
        let soirs = blocs.filter { $0.genre == .hotelSoir }
        let vise = etapes.last?.etape.flatMap { voyage.hebergementVise(depuis: $0, apres: jour) }
        let soir = soirs.first { $0.etape === vise } ?? soirs.first
        let aller = transports.first { $0.extremite == .aller }
        let retour = transports.first { $0.extremite == .retour }
        let activites = blocs.filter { $0.genre == .etape || $0.genre == .transport }

        // De une heure avant la fin de la nuit d'hôtel à une heure après le début de celle du soir.
        var debut = max(0, (matin?.fin ?? activites.map(\.debut).min() ?? 8 * 60) - 60)
        var fin = min(24 * 60, (soir?.debut ?? activites.map(\.fin).max() ?? 20 * 60) + 60)
        if fin < debut + 60 { fin = min(24 * 60, debut + 60); debut = min(debut, fin - 60) }

        let rangs = voyage.etapes(du: jour).filter { $0.coordonnee != nil }
        var arrets: [Arret] = []
        /// Pour chaque arrêt : le bloc de transport qui en part.
        var departs: [Bloc?] = []

        if let aller, let t = aller.transport, let c = t.departCoordonnee {
            arrets.append(Arret(id: "aller", titre: t.de.isEmpty ? "Départ" : t.de, detail: "", symbole: "house.fill", genre: .extremite,
                                rang: nil, coordonnee: c, heureArrivee: nil, heureDepart: aller.debut))
            departs.append(aller)
        }
        if let matin, let h = matin.etape, let c = h.coordonnee {
            arrets.append(Arret(id: "matin-\(h.uid)", titre: matin.titre, detail: matin.detail, symbole: "bed.double.fill", genre: .hotel,
                                rang: nil, coordonnee: c, heureArrivee: nil, heureDepart: matin.fin, images: Images(h)))
            departs.append(transports.first { $0.extremite == nil && $0.etape === h })
        }
        for b in etapes {
            guard let e = b.etape, let c = e.coordonnee else { continue }
            let sous = e.sousEtapes.enumerated().compactMap { i, s in
                s.coordonnee.map { SousArret(id: s.uid, titre: s.titre.isEmpty ? "Sous-étape \(i + 1)" : s.titre, rang: i + 1, coordonnee: $0, images: Images(s)) }
            }
            arrets.append(Arret(id: e.uid, titre: b.titre, detail: b.detail, symbole: e.categorie.symbole, genre: .etape,
                                rang: rangs.firstIndex { $0 === e }.map { $0 + 1 }, coordonnee: c,
                                heureArrivee: b.debut, heureDepart: b.fin, sous: sous, images: Images(e)))
            departs.append(transports.first { $0.extremite == nil && $0.etape === e })
        }
        if let soir, let h = soir.etape, let c = h.coordonnee {
            arrets.append(Arret(id: "soir-\(h.uid)", titre: soir.titre, detail: soir.detail, symbole: "bed.double.fill", genre: .hotel,
                                rang: nil, coordonnee: c, heureArrivee: soir.debut, heureDepart: nil, images: Images(h)))
            departs.append(nil)
        }
        if let retour, let t = retour.transport, let c = t.arriveeCoordonnee {
            if !departs.isEmpty { departs[departs.count - 1] = retour }
            arrets.append(Arret(id: "retour", titre: t.vers.isEmpty ? "Arrivée" : t.vers, detail: "", symbole: "house.fill", genre: .extremite,
                                rang: nil, coordonnee: c, heureArrivee: retour.fin, heureDepart: nil))
            departs.append(nil)
        }
        guard !arrets.isEmpty else { return nil }

        // Sous-étapes : chacune garde sa durée (30 min par défaut), les trajets entre elles 10 min, le tout à l'échelle du temps passé sur place.
        // Le trajet qui mène à l'étape arrive directement à la première, celui qui en repart quitte la dernière.
        let sousEtapes: [String: [Etape]] = Dictionary(uniqueKeysWithValues: etapes.compactMap { b in
            b.etape.map { ($0.uid, $0.sousEtapes.filter { $0.coordonnee != nil }) }
        })

        var morceaux: [Morceau] = []
        var aCharger: [(CLLocationCoordinate2D, CLLocationCoordinate2D, ModeTransport)] = []
        let minimum = max(4, (fin - debut) * 0.02)
        var t = debut

        func ajouterSejour(_ i: Int, de d: Double, a f: Double) {
            let a = arrets[i]
            let sous = sousEtapes[a.id] ?? []
            guard !sous.isEmpty, f > d else {
                morceaux.append(Morceau(debut: d, fin: f, points: [sous.isEmpty ? a.coordonnee : a.entree], arret: i, sousArret: sous.isEmpty ? nil : 0))
                return
            }
            // Poids de chaque morceau : sous-étape → trajet → sous-étape… (on arrive directement à la première).
            var plan: [(poids: Double, morceau: Morceau)] = []
            var precedent: (c: CLLocationCoordinate2D, transport: Transport?)?
            for (k, s) in sous.enumerated() {
                let c = s.coordonnee!
                if let precedent {
                    let tr = precedent.transport
                    if let tr, tr.mode.aUnItineraire, tr.itineraireGoogle(precedent.c, c) == nil { aCharger.append((precedent.c, c, tr.mode)) }
                    plan.append((10, Morceau(debut: 0, fin: 0, points: trace(precedent.c, c, tr), mode: tr?.mode, trajetSous: true, arret: i, sousArret: k)))
                }
                plan.append((s.duree ?? 30, Morceau(debut: 0, fin: 0, points: [c], arret: i, sousArret: k)))
                precedent = (c, s.transport)
            }
            let total = plan.reduce(0) { $0 + $1.poids }
            var curseur = d
            for (poids, var m) in plan {
                m.debut = curseur
                m.fin = curseur + (f - d) * poids / total
                curseur = m.fin
                morceaux.append(m)
            }
        }

        for i in arrets.indices {
            arrets[i].visibleDe = t
            guard i + 1 < arrets.count else {
                ajouterSejour(i, de: t, a: max(fin, t))
                break
            }
            let bloc = departs[i]
            var depart = bloc?.debut ?? arrets[i].heureDepart ?? t
            var arrivee = bloc?.fin ?? arrets[i + 1].heureArrivee ?? depart
            // Chaque arrêt a un peu de temps sur place, même si son heure est passée (étape placée avant une autre plus matinale).
            depart = max(depart, i == 0 ? t : t + minimum)
            arrivee = max(arrivee, depart)
            // Pas de temps pour aller d'une étape à l'autre : un court trajet, pris sur la visite.
            if arrivee - depart < minimum {
                let recul = min(minimum - (arrivee - depart), (depart - t) / 2)
                depart -= max(recul, 0)
                arrivee = max(arrivee, depart + minimum)
            }
            ajouterSejour(i, de: t, a: depart)
            // De la dernière sous-étape de l'arrêt (ou de l'arrêt) à la première sous-étape du suivant (ou à lui).
            let a = arrets[i].sortie, b = arrets[i + 1].entree
            let points = trace(a, b, bloc?.transport)
            if let tr = bloc?.transport, tr.mode.aUnItineraire, tr.itineraireGoogle(a, b) == nil {
                aCharger.append((a, b, tr.mode))
            }
            morceaux.append(Morceau(debut: depart, fin: arrivee, points: points, mode: bloc?.transport?.mode, trajet: true, arret: i))
            arrets[i].modeSuivant = bloc?.transport?.mode
            t = arrivee
        }
        fin = max(fin, t)

        for i in morceaux.indices { morceaux[i].cumul = cumul(morceaux[i].points) }
        // Les photos : de la moitié du trajet qui mène à l'arrêt à la moitié du suivant (du début ou jusqu'à la fin de la journée aux bouts).
        for i in arrets.indices {
            let entrant = morceaux.last { $0.trajet && $0.arret == i - 1 }
            let sortant = morceaux.first { $0.trajet && $0.arret == i }
            arrets[i].imagesDe = entrant.map { ($0.debut + $0.fin) / 2 } ?? debut
            arrets[i].imagesA = sortant.map { ($0.debut + $0.fin) / 2 } ?? fin
        }
        // Les sous-étapes s'affichent à mi-chemin du trajet qui mène à l'étape, et jusqu'à mi-chemin du suivant.
        for i in arrets.indices where !arrets[i].sous.isEmpty {
            let entrant = morceaux.last { $0.trajet && $0.arret == i - 1 }
            let sortant = morceaux.first { $0.trajet && $0.arret == i }
            let sejour = morceaux.filter { !$0.trajet && $0.arret == i }
            let arrivee = sejour.first?.debut ?? arrets[i].visibleDe
            let depart = sejour.last?.fin ?? arrivee
            arrets[i].visibleDe = entrant.map { ($0.debut + $0.fin) / 2 } ?? max(debut, arrivee - 30)
            arrets[i].visibleA = sortant.map { ($0.debut + $0.fin) / 2 } ?? depart + 30
        }
        return ParcoursJour(debut: debut, fin: fin, arrets: arrets, morceaux: morceaux, aCharger: aCharger)
    }

    /// Région qui montre tous ces points, avec de la marge.
    static func region(_ points: [CLLocationCoordinate2D], marge: Double = 1.6, minimum: Double = 0.012) -> MKCoordinateRegion? {
        guard let premier = points.first else { return nil }
        var minLat = premier.latitude, maxLat = premier.latitude, minLon = premier.longitude, maxLon = premier.longitude
        for p in points {
            minLat = min(minLat, p.latitude); maxLat = max(maxLat, p.latitude)
            minLon = min(minLon, p.longitude); maxLon = max(maxLon, p.longitude)
        }
        let span = MKCoordinateSpan(latitudeDelta: min(max((maxLat - minLat) * marge, minimum), 170),
                                    longitudeDelta: min(max((maxLon - minLon) * marge, minimum), 340))
        return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2), span: span)
    }
}

// MARK: - Lecture

/// Le jour à afficher en lecture.
struct ParcoursJourChoisi: Identifiable {
    let jour: Date
    let numero: Int
    var id: Date { jour }
}

/// « Jouer la journée » : une icône parcourt les étapes dans l'ordre et à l'heure prévus.
/// Joué sur l'écran Itinéraire lui-même : la carte prend toute la place et suit la lumière du jour (couchant, crépuscule, nuit),
/// le bandeau du haut montre le ciel et le temps de l'heure, et les photos de l'étape se posent sur les côtés, hors du tracé :
/// plusieurs à la fois quand la place le permet.
struct ParcoursJourView: View {
    let voyage: Voyage
    let jour: Date
    let numero: Int
    /// Referme le parcours et rend l'écran Itinéraire.
    let fermer: () -> Void
    @Environment(\.colorScheme) private var aspectSysteme
    @State private var parcours: ParcoursJour?
    /// Augmente à chaque nouveau calcul du parcours : la carte ne se redessine que si quelque chose y change.
    @State private var versionParcours = 0
    @State private var pret = false
    @State private var temps: Double = 0
    @State private var lecture = false
    /// Vitesse de lecture (×1, ×2 ou ×0,5) : l'horloge, l'icône et la caméra suivent.
    @State private var facteur: Double = 1
    @State private var camera: MapCameraPosition = .automatic
    /// Change quand la carte bouge (glissée, zoomée, cadrage animé) : l'icône suit.
    @State private var mouvementsCarte = 0
    @State private var itineraires = Itineraires.shared
    @State private var meteo = MeteoHoraire.shared
    /// Le lieu de la météo du jour (celle de la carte du jour dans le Programme) : l'animation en montre le détail heure par heure.
    @State private var lieuMeteoJour: CLLocationCoordinate2D?
    /// Ce que montre la carte, et sa taille : sert à limiter la vitesse de l'icône à l'écran.
    @State private var regionVisible: MKCoordinateRegion?
    @State private var tailleCarte: CGSize = .zero
    /// Le mouvement de caméra en cours (zoom, dézoom, déplacement), animé image par image.
    @State private var mouvement: MouvementCamera?
    /// L'arrivée sur une étape cadrée de près : la caméra s'y rend pendant la fin du trajet, et l'icône s'y pose
    /// au moment où le cadrage s'achève.
    @State private var approche: Approche?
    /// Le cadrage déjà atteint par la dernière approche : rien à refaire à l'arrivée.
    @State private var approcheFaite: String?
    /// L'image précédente de l'horloge : l'icône et la caméra avancent du temps réellement écoulé.
    @State private var dernierTic: Date?
    /// Avant la lecture : itinéraires, météo, photos et fonds de carte se chargent, pour que tout soit prêt.
    @State private var preparation = false
    /// Les photos des étapes, déjà décodées : elles s'affichent sans à-coup.
    @State private var imagesPretes: [String: CGImage] = [:]
    /// Un itinéraire arrivé en pleine lecture et qui change le trajet en cours : appliqué au trajet suivant.
    @State private var parcoursEnAttente: ParcoursJour?
    /// Le côté où sont posées les photos de l'étape : choisi quand elles apparaissent, gardé tant qu'il reste dégagé.
    @State private var placePhotos: PlacePhotos?
    /// Pour chaque lieu (étape ou sous-étape), le temps de lecture (secondes, vitesse comprise) passé à montrer ses photos :
    /// elles défilent à ce rythme, et la lecture attend sur place qu'on les ait toutes vues.
    @State private var photosVues: [String: Double] = [:]
    /// Temps passé sur chaque photo d'un lieu, à vitesse ×1 (secondes).
    private let dureePhoto: Double = 1.5
    /// Ce qui flotte sur la carte : en haut (jour, météo, nom de l'étape) et en bas (commandes). Leur hauteur laisse libre
    /// le cadrage de la carte ; leurs bords (à l'écran) bornent la place des photos.
    @State private var hauteurHaut: CGFloat = 0
    @State private var hauteurBas: CGFloat = 0
    @State private var basDuHaut: CGFloat = 0
    @State private var hautDuBas: CGFloat = 0
    /// Hauteur du nom de l'étape, fixe pour que le cadrage ne bouge pas quand il change.
    private let hauteurTitre: CGFloat = 64
    /// Durée d'un zoom, d'un dézoom ou d'un déplacement de la carte (secondes), à vitesse ×1.
    private let dureeZoom: Double = 1.5
    /// Vitesse maximale de l'icône à l'écran (points par seconde), à vitesse ×1.
    private let vitesseMax: Double = 70
    /// Durée maximale d'un transport (secondes, à vitesse ×1), sans compter le temps passé à regarder des photos.
    private let dureeMaxTrajet: Double = 5
    /// Durée minimale d'un transport (secondes, à vitesse ×1), pour qu'on voie l'icône se déplacer même sur un court trajet.
    private let dureeMinTrajet: Double = 1.5
    /// Le transport en cours et le temps réel déjà passé dessus (hors photos à regarder).
    @State private var suiviTrajet: SuiviTrajet?

    private var couleur: Color { CarteDuVoyage.couleur(du: numero - 1) }
    private var zone: TimeZone { voyage.fuseau(du: jour) }
    /// Grand écran (iPad, Mac) : le nom de l'étape tient entre le jour et la météo, sur la même ligne.
    private var large: Bool { tailleCarte.width >= 760 }

    var body: some View {
        let ciel = parcours.map { etatCiel($0) }
        // La nuit tombe peu à peu : la carte se teinte d'or puis de rose au coucher, bleuit au crépuscule et ne passe
        // en sombre qu'à la fin du crépuscule (soleil à 6° sous l'horizon), quand elle est déjà presque noire.
        // Le matin, la même chose à l'envers.
        let nuit = (ciel?.hauteur ?? 10) < -6
        ZStack {
            if let parcours {
                // La carte prend tout l'écran ; ses cadrages laissent libres le haut et le bas, où flottent la météo et les commandes.
                carte(parcours, nuit: nuit, hauteurSoleil: ciel?.hauteur ?? 90)
            } else {
                Color.fondParcours
                if pret {
                    ContentUnavailableView("Rien à parcourir", systemImage: "map",
                                           description: Text("Aucune étape ni aucun hébergement de ce jour n'a de lieu sur la carte."))
                } else {
                    ProgressView()
                }
            }
        }
        .overlay(alignment: .top) {
            haut(ciel)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { hauteurHaut = $0.height; basDuHaut = $0.maxY }
        }
        .overlay(alignment: .bottom) {
            if let parcours {
                bas(parcours)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { hauteurBas = $0.height; hautDuBas = $0.minY }
            }
        }
        .environment(\.colorScheme, nuit ? .dark : aspectSysteme)
        .animation(.easeInOut(duration: 0.8), value: nuit)
        .background { horloge }
        .task { await preparer() }
        .onChange(of: lecture) { _, enLecture in
            dernierTic = nil
            approche = nil
            if enLecture, let p = parcours, temps >= p.fin - 0.5 { temps = p.debut; photosVues = [:] }
            if !enLecture, let attente = parcoursEnAttente { remplacer(par: attente) }
        }
        .onChange(of: itineraires.trajets.count) {
            // Un itinéraire est arrivé : le tracé suit désormais la route (en pleine lecture, sans toucher au trajet en cours).
            guard let p = ParcoursJour.calculer(voyage: voyage, jour: jour) else { return }
            if lecture, let actuel = parcours, !ParcoursJour.memeTrace(actuel, p, a: temps) {
                parcoursEnAttente = p
            } else {
                remplacer(par: p)
            }
        }
        .onChange(of: cleCamera) { _, cle in cadrer(cle) }
        .onDisappear { mouvement = nil; lecture = false }
    }

    private func remplacer(par p: ParcoursJour) {
        approche = nil
        parcours = p
        parcoursEnAttente = nil
        versionParcours += 1
    }

    /// En haut de la carte : le bouton pour refermer et le jour à gauche, la météo à droite, et le nom de l'étape
    /// (entre les deux sur grand écran, dessous sur iPhone).
    private func haut(_ ciel: EtatCiel?) -> some View {
        let ligne = HStack(alignment: .top, spacing: 10) {
            Button { fermer() } label: {
                Image(systemName: "xmark").font(.body.bold())
                    .frame(width: 38, height: 38)
                    .background(.regularMaterial, in: Circle())
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Revenir à l'itinéraire")
            .accessibilityLabel("Fermer le parcours")
            VStack(alignment: .leading, spacing: 0) {
                Text("JOUR \(numero)").font(.caption.bold()).foregroundStyle(couleur.eclaircie(0.45))
                Text(jour.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.subheadline.weight(.semibold))
            }
            .padding(.top, 1)
            .allowsHitTesting(false)
            Spacer(minLength: 0)
            if let ciel { meteoDuBandeau(ciel).allowsHitTesting(false) }
        }
        return Group {
            if large {
                ligne.overlay(alignment: .top) {
                    titre.frame(maxWidth: max(tailleCarte.width - 2 * 270, 200))
                }
            } else {
                VStack(spacing: 2) { ligne; titre }
            }
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 6)
        // Comme sur les cartes des jours : le contenu en clair, avec une ombre légère, sur le ciel de l'heure.
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
        .background {
            ZStack {
                if let ciel {
                    CielBandeau(jour: jour, code: ciel.code)
                        .equatable()
                        .id(ciel.code ?? -1)
                        .transition(.opacity)
                    // Le soleil baisse : le ciel prend les couleurs de l'aube ou du couchant, puis celles de la nuit.
                    LinearGradient(colors: [ciel.haut, ciel.bas], startPoint: .top, endPoint: .bottom)
                        .opacity(min(max((8 - ciel.hauteur) / 12, 0), 1) * 0.9)
                    Etoiles().opacity(min(max((-4 - ciel.hauteur) / 8, 0), 1))
                } else {
                    Rectangle().fill(.regularMaterial)
                }
            }
            .animation(.easeInOut(duration: 1.2), value: ciel?.code)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 26, bottomTrailingRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
            .ignoresSafeArea(edges: .top)
        }
    }

    /// À droite du bandeau : le temps qu'il fait à l'heure de la lecture (symbole, température, ciel).
    private func meteoDuBandeau(_ ciel: EtatCiel) -> some View {
        HStack(spacing: 8) {
            if let code = ciel.code {
                Image(systemName: Self.symboleCiel(code, nuit: ciel.hauteur < -0.833))
                    .symbolRenderingMode(.multicolor)
                    .font(large ? .largeTitle : .title)
                    .contentTransition(.symbolEffect(.replace))
            }
            VStack(alignment: .trailing, spacing: 0) {
                if let t = ciel.temperature {
                    Text("\(Int(t.rounded()))°").font((large ? Font.title : .title2).bold()).monospacedDigit()
                        .contentTransition(.numericText())
                }
                if let libelle = ciel.libelle {
                    Text(libelle).font(.caption.weight(.semibold)).lineLimit(1)
                }
            }
        }
        .animation(.easeInOut(duration: 0.4), value: ciel.code)
        .animation(.easeInOut(duration: 0.4), value: ciel.temperature.map { Int($0.rounded()) })
        .accessibilityElement(children: .combine)
    }

    /// Le symbole du temps (code WMO) ; la nuit, la lune remplace le soleil.
    static func symboleCiel(_ code: Int, nuit: Bool) -> String {
        switch code {
        case 0: nuit ? "moon.stars.fill" : "sun.max.fill"
        case 1, 2: nuit ? "cloud.moon.fill" : "cloud.sun.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51...57: "cloud.drizzle.fill"
        case 61...67: "cloud.rain.fill"
        case 80...82: nuit ? "cloud.moon.rain.fill" : "cloud.sun.rain.fill"
        case 71...77, 85, 86: "cloud.snow.fill"
        case 95...99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }

    /// Le nom de l'étape (et de la sous-étape), qui se précise en apparaissant.
    @ViewBuilder private var titre: some View {
        if let parcours {
            let cle = cleTitre(parcours)
            ZStack {
                titreEtape(parcours)
                    .id(cle)
                    .transition(.asymmetric(insertion: .modifier(active: Apparition(part: 1, echelle: 1.25), identity: Apparition(part: 0, echelle: 1)),
                                            removal: .modifier(active: Apparition(part: 1, echelle: 0.85), identity: Apparition(part: 0, echelle: 1))))
            }
            .frame(maxWidth: .infinity)
            .frame(height: hauteurTitre)
            .animation(.easeOut(duration: 0.45), value: cle)
            .allowsHitTesting(false)
        }
    }

    /// En bas de la carte : les commandes de lecture (et, au-dessus, la préparation du parcours, sans changer leur hauteur).
    private func bas(_ p: ParcoursJour) -> some View {
        commandes(p)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            .overlay(alignment: .top) {
                if preparation {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Préparation du parcours…").font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .fixedSize()
                    // Posée au-dessus des commandes : son bas sur leur haut, un peu plus haut.
                    .frame(height: 0, alignment: .bottom)
                    .offset(y: -12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: preparation)
            .frame(maxWidth: 760)
            .padding(.horizontal, 12).padding(.bottom, 12)
    }

    // MARK: Carte

    /// La teinte posée sur la carte (en produit : blanc ne change rien) selon la hauteur du soleil : rien en plein jour,
    /// l'or de fin d'après-midi, le rose du couchant, le violet puis le bleu du crépuscule. Sous -6°, la carte est sombre
    /// et la teinte, d'un bleu léger, s'accorde avec elle pour que le passage ne se voie presque pas.
    static func voileCarte(hauteurSoleil h: Double) -> Color {
        typealias RVB = (Double, Double, Double)
        let reperes: [(Double, RVB)] = h >= -6
            ? [(-6, (0.16, 0.19, 0.36)), (-3, (0.48, 0.44, 0.68)), (0, (0.97, 0.70, 0.60)), (4, (1.0, 0.92, 0.80)), (10, (1, 1, 1))]
            : [(-12, (0.66, 0.72, 0.95)), (-6, (0.80, 0.85, 1.0))]
        if h <= reperes.first!.0 { let c = reperes.first!.1; return Color(red: c.0, green: c.1, blue: c.2) }
        if h >= reperes.last!.0 { let c = reperes.last!.1; return Color(red: c.0, green: c.1, blue: c.2) }
        let i = reperes.indices.dropLast().first { h >= reperes[$0].0 && h < reperes[$0 + 1].0 } ?? 0
        let (a, b) = (reperes[i], reperes[i + 1])
        let f = (h - a.0) / (b.0 - a.0)
        return Color(red: a.1.0 + (b.1.0 - a.1.0) * f, green: a.1.1 + (b.1.1 - a.1.1) * f, blue: a.1.2 + (b.1.2 - a.1.2) * f)
    }

    private func carte(_ p: ParcoursJour, nuit: Bool, hauteurSoleil: Double) -> some View {
        let position = p.position(a: temps)
        let mode = p.mode(a: temps)
        let enCours = p.traceEnCours(a: temps)
        let actuelle = p.sousArret(a: temps)
        let sousVisibles = p.arrets.indices.filter { p.sousEtapesVisibles(p.arrets[$0], a: temps) }
        return MapReader { proxy in
            // La carte elle-même ne se redessine que lorsqu'un trajet s'achève, que des sous-étapes paraissent,
            // que la caméra bouge ou que la nuit tombe ; l'icône et le trajet en cours sont dessinés par-dessus, à chaque image.
            CarteDuParcours(parcours: p, version: versionParcours,
                            finis: p.finis(a: temps),
                            sousVisibles: sousVisibles,
                            sousActive: actuelle.map { [$0.arret, $0.sous] } ?? [],
                            couleur: couleur, couleurNuit: voyage.couleurNuit(apres: jour), camera: camera, nuit: nuit,
                            changerCamera: { camera = $0 },
                            cameraBouge: { region in
                                mouvementsCarte += 1
                                regionVisible = region
                            })
                .equatable()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { tailleCarte = $0 }
                .safeAreaPadding(EdgeInsets(top: hauteurHaut + 8, leading: 0, bottom: hauteurBas + 8, trailing: 0))
                // Pas de voile flou sous la barre du haut : la carte reste nette jusqu'en haut.
                .sansEffetDeBord()
                // La lumière de l'heure, qui change en continu avec le soleil.
                .overlay {
                    Self.voileCarte(hauteurSoleil: hauteurSoleil)
                        .blendMode(.multiply)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                // Par-dessus la carte : le trajet en cours, les photos de l'étape sur un côté, et l'icône,
                // qui reste ainsi au-dessus des repères des étapes.
                .overlay {
                    GeometryReader { geo in
                        let _ = mouvementsCarte
                        let origine = geo.frame(in: .global).origin
                        let ecran: (CLLocationCoordinate2D) -> CGPoint? = { c in
                            proxy.convert(c, to: .global).map { CGPoint(x: $0.x - origine.x, y: $0.y - origine.y) }
                        }
                        let pointIcone = position.flatMap(ecran)
                        let images = imagesActuelles(p)
                        // Les photos restent entre le nom de l'étape et les commandes.
                        let haut = basDuHaut > 0 ? basDuHaut - origine.y + 8 : 8
                        let bas = (hautDuBas > 0 ? hautDuBas - origine.y : geo.size.height) - 8
                        let cote = min(300, max(140, geo.size.width * 0.3), max((bas - haut) * 0.6, 100))
                        let places = Self.emplacements(taille: geo.size, haut: haut, bas: bas, cote: cote)
                        let choisies = placePhotos.map { $0.cle == images?.id ? $0.indices.filter { $0 < places.count } : [] } ?? []
                        // L'icône passe sous une photo : elles cherchent une autre place.
                        let couverte = pointIcone.map { q in
                            choisies.contains { Self.cadre(places[$0], cote: cote).insetBy(dx: -24, dy: -24).contains(q) }
                        } ?? false
                        // Ce qui peut changer la place libre : d'autres photos, la caméra qui s'arrête ou que l'on déplace,
                        // des sous-étapes qui paraissent, l'icône qui passe dessous, la taille de l'écran.
                        let declencheur = "\(images?.id ?? "")|\(mouvement == nil)|\(couverte)|\(sousVisibles)|\(Self.cleRegion(regionVisible))|\(Int(geo.size.width))×\(Int(geo.size.height))"
                        ZStack(alignment: .topLeading) {
                            if let enCours {
                                traceEnCours(enCours.compactMap(ecran), reperes: p.arrets.compactMap { ecran($0.coordonnee) },
                                             reperesSous: p.arrets.filter { p.sousEtapesVisibles($0, a: temps) }.flatMap { $0.sous.compactMap { ecran($0.coordonnee) } })
                            }
                            ZStack(alignment: .topLeading) {
                                if let images, !choisies.isEmpty {
                                    // k photos à la fois, une par place ; s'il y en a plus, elles défilent par groupes de k.
                                    let k = min(choisies.count, images.nombre)
                                    let page = pageDevant(images, k)
                                    ForEach(0..<k, id: \.self) { j in
                                        let devant = (page * k + j) % images.nombre
                                        pile(images, devant: devant, suivante: images.nombre > k ? (devant + k) % images.nombre : nil, cote: cote)
                                            // Les photos changent l'une après l'autre, pas toutes d'un coup.
                                            .animation(.spring(duration: 0.55, bounce: 0.15).delay(Double(j) * 0.15), value: page)
                                            .position(places[choisies[j]])
                                            .id("\(images.id)-\(j)")
                                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                                    }
                                }
                            }
                            .animation(.spring(duration: 0.5, bounce: 0.2), value: "\(images?.id ?? "")|\(choisies)")
                            if let pointIcone { icone(mode).position(pointIcone) }
                        }
                        // Les places des photos se choisissent quand elles apparaissent, quand la caméra s'arrête et quand l'icône
                        // les rejoint ; pas à chaque image : compter ce que le tracé recouvre coûte trop pour cela.
                        .onChange(of: declencheur, initial: true) {
                            guard let images else { placePhotos = nil; return }
                            if mouvement != nil, !choisies.isEmpty { return }
                            let scores = Self.encombrements(places, cote: cote, aEviter: pointsAEviter(p, ecran), icone: pointIcone)
                            // La photo principale reste où elle est tant que le tracé y passe à peine ; les autres,
                            // tant que rien du parcours ne passe dessous.
                            var garde = choisies.enumerated().filter { j, i in j == 0 ? scores[i] < 4 : scores[i] == 0 }.map(\.element)
                            let ordre = scores.indices.sorted { (scores[$0], $0) < (scores[$1], $1) }
                            if garde.isEmpty, let meilleure = ordre.first { garde = [meilleure] }
                            // D'autres photos à côté, seulement là où rien du parcours ne passe, sans se chevaucher.
                            for i in ordre where garde.count < min(images.nombre, 4) && scores[i] == 0 && !garde.contains(i) {
                                let zone = Self.cadre(places[i], cote: cote).insetBy(dx: -10, dy: -10)
                                if !garde.contains(where: { zone.intersects(Self.cadre(places[$0], cote: cote)) }) { garde.append(i) }
                            }
                            if garde != choisies { placePhotos = PlacePhotos(cle: images.id, indices: garde) }
                        }
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }
        }
    }

    /// Où poser les photos : sur les côtés de la carte, en haut, en bas ou au milieu, entre le nom de l'étape et les commandes.
    /// Dans l'ordre de préférence à égalité.
    private static func emplacements(taille: CGSize, haut: CGFloat, bas: CGFloat, cote: CGFloat) -> [CGPoint] {
        let marge: CGFloat = 18
        let gauche = marge + cote / 2, droite = max(taille.width - marge - cote / 2, gauche)
        // En bas, la place du logo et des mentions de Plans.
        let yHaut = haut + cote / 2 + 6, yBas = bas - cote / 2 - 30
        guard yBas > yHaut else {
            let y = (haut + bas) / 2
            return [CGPoint(x: droite, y: y), CGPoint(x: gauche, y: y)]
        }
        let yMilieu = (yHaut + yBas) / 2
        return [CGPoint(x: droite, y: yHaut), CGPoint(x: gauche, y: yHaut), CGPoint(x: droite, y: yBas),
                CGPoint(x: gauche, y: yBas), CGPoint(x: droite, y: yMilieu), CGPoint(x: gauche, y: yMilieu)]
    }

    /// La région affichée, à un dixième de sa taille près : change quand la carte bouge vraiment, pas au moindre frémissement.
    private static func cleRegion(_ r: MKCoordinateRegion?) -> String {
        guard let r, r.span.latitudeDelta > 0, r.span.longitudeDelta > 0 else { return "" }
        let pasLat = r.span.latitudeDelta / 10, pasLon = r.span.longitudeDelta / 10
        return "\(Int((r.center.latitude / pasLat).rounded())),\(Int((r.center.longitude / pasLon).rounded())),\(Int(log2(r.span.latitudeDelta) * 4))"
    }

    private static func cadre(_ centre: CGPoint, cote: CGFloat) -> CGRect {
        CGRect(x: centre.x - cote / 2, y: centre.y - cote / 2, width: cote, height: cote)
    }

    /// Combien de points du parcours passent sous chaque emplacement (beaucoup plus si l'icône y est).
    private static func encombrements(_ places: [CGPoint], cote: CGFloat, aEviter: [CGPoint], icone: CGPoint?) -> [Int] {
        places.map { c in
            let zone = cadre(c, cote: cote).insetBy(dx: -14, dy: -14)
            var n = aEviter.reduce(0) { $0 + (zone.contains($1) ? 1 : 0) }
            if let icone, zone.insetBy(dx: -24, dy: -24).contains(icone) { n += 1000 }
            return n
        }
    }

    // MARK: Nom et photos de l'étape

    /// L'arrêt dont on montre le titre et les photos : de la moitié du trajet qui y mène à la moitié du trajet suivant.
    private func arretAffiche(_ p: ParcoursJour) -> Int? {
        guard !p.morceaux.isEmpty else { return nil }
        return p.arrets.indices.last { temps >= p.arrets[$0].imagesDe && temps <= p.arrets[$0].imagesA }
    }

    /// La sous-étape de cet arrêt où l'on se trouve (pas en chemin vers elle).
    private func sousAffichee(_ p: ParcoursJour, _ i: Int) -> Int? {
        let m = p.morceaux[p.indice(a: temps)]
        guard m.arret == i, !m.trajet, !m.trajetSous, let k = m.sousArret, k < p.arrets[i].sous.count else { return nil }
        return k
    }

    /// Change quand le titre change (autre étape, autre sous-étape).
    private func cleTitre(_ p: ParcoursJour) -> String {
        guard let i = arretAffiche(p) else { return "" }
        return "\(i)-\(sousAffichee(p, i) ?? -1)"
    }

    /// En haut de la carte, sans cadre : l'étape (et la sous-étape où l'on est), en même temps que ses photos.
    /// Pas de titre pour les trajets. Le texte est détouré du fond de la carte pour rester lisible.
    private func titreEtape(_ p: ParcoursJour) -> some View {
        VStack(spacing: 2) {
            if let i = arretAffiche(p) {
                let a = p.arrets[i]
                Text(a.titre).font(.title.bold()).lineLimit(1)
                if let k = sousAffichee(p, i) {
                    Label(a.sous[k].titre, systemImage: "arrow.turn.down.right")
                        .font(.headline).foregroundStyle(couleur.eclaircie(0.45)).lineLimit(1)
                } else if !Self.horaires(a).isEmpty {
                    Text(Self.horaires(a)).font(.headline).foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .minimumScaleFactor(0.6)
        .multilineTextAlignment(.center)
        // Posé sur le ciel du bandeau : une ombre un peu plus marquée que le reste, le titre restant lisible sur un nuage clair.
        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
        .padding(.horizontal, 8)
    }

    static func horaires(_ a: ParcoursJour.Arret) -> String {
        switch (a.heureArrivee, a.heureDepart) {
        case let (d?, f?): "\(heure(d)) – \(heure(f))"
        case let (nil, f?): "Départ \(heure(f))"
        case let (d?, nil): "Arrivée \(heure(d))"
        default: ""
        }
    }

    /// Les images de l'étape dont on approche, où l'on est ou que l'on quitte (de la moitié du trajet aller
    /// à la moitié du trajet suivant) ; celles de la sous-étape quand on s'y trouve et qu'elle en a.
    private func imagesActuelles(_ p: ParcoursJour) -> ImagesAffichees? {
        guard let i = arretAffiche(p) else { return nil }
        let a = p.arrets[i]
        func resultat(_ id: String, _ images: ParcoursJour.Images) -> ImagesAffichees? {
            images.vide ? nil : ImagesAffichees(id: id, images: images, nombre: max(images.documents.count, 1))
        }
        if let k = sousAffichee(p, i), let r = resultat(a.sous[k].id, a.sous[k].images) { return r }
        return resultat(a.id, a.images)
    }

    /// Le trajet en cours, de son départ à l'icône, à l'écran. Il s'efface sur les repères des étapes et des
    /// sous-étapes, que la carte dessine dessous (centrés sur leur lieu ; celui d'une sous-étape, au-dessus de son nom).
    private func traceEnCours(_ points: [CGPoint], reperes: [CGPoint], reperesSous: [CGPoint]) -> some View {
        Canvas { ctx, _ in
            guard let premier = points.first else { return }
            var chemin = Path()
            chemin.move(to: premier)
            for q in points.dropFirst() { chemin.addLine(to: q) }
            ctx.stroke(chemin, with: .color(couleur), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            ctx.blendMode = .clear
            for q in reperes {
                ctx.fill(Path(ellipseIn: CGRect(x: q.x - 14, y: q.y - 14, width: 28, height: 28)), with: .color(.black))
            }
            for q in reperesSous {
                ctx.fill(Path(ellipseIn: CGRect(x: q.x - 12, y: q.y - 21, width: 24, height: 24)), with: .color(.black))
            }
        }
    }

    private static func clePhoto(_ d: Document) -> String { "doc-\(d.uid)-\(d.donnees.count)" }
    private static func clePhoto(_ url: URL) -> String { "url-\(url.absoluteString)" }

    /// Les photos de l'étape, en pile sur un côté de la carte. Quand il y en a plusieurs, elles défilent : celle de devant
    /// s'en va sur le côté et la suivante, qui dépassait derrière, passe devant ; un badge dit où l'on en est (2 / 5).
    private func pile(_ i: ImagesAffichees, devant k: Int, suivante: Int?, cote: CGFloat) -> some View {
        ZStack {
            if let suivante {
                photo(i, suivante, cote: cote * 0.92)
                    .rotationEffect(.degrees(5))
                    .offset(x: cote * 0.07, y: -cote * 0.04)
                    .id("derriere-\(suivante)")
                    .transition(.opacity)
            }
            photo(i, k, cote: cote)
                .rotationEffect(.degrees(-2))
                .overlay(alignment: .bottomTrailing) {
                    if suivante != nil {
                        Text("\(k + 1) / \(i.nombre)").font(.callout.bold()).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(10)
                    }
                }
                .id("devant-\(k)")
                // La suivante vient de derrière ; celle qui s'en va glisse sur le côté en tournant.
                .transition(.asymmetric(
                    insertion: .modifier(active: Defilement(decalage: cote * 0.07, rotation: 7, echelle: 0.92, opacite: 0.6),
                                         identity: Defilement(decalage: 0, rotation: 0, echelle: 1, opacite: 1)),
                    removal: .modifier(active: Defilement(decalage: -cote * 0.7, rotation: -14, echelle: 0.95, opacite: 0),
                                       identity: Defilement(decalage: 0, rotation: 0, echelle: 1, opacite: 1))))
                .zIndex(1)
        }
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
    }

    /// Combien de photos du lieu sont montrées en même temps : autant que de places libres autour du tracé.
    private func aLaFois(_ i: ImagesAffichees) -> Int {
        guard let place = placePhotos, place.cle == i.id, !place.indices.isEmpty else { return 1 }
        return min(place.indices.count, i.nombre)
    }

    /// Temps passé sur un groupe de `k` photos (secondes, à vitesse ×1) : un peu plus quand il y en a plusieurs à regarder.
    private func dureeGroupe(_ k: Int) -> Double { dureePhoto + 0.6 * Double(max(k, 1) - 1) }

    /// Le groupe de photos montré : un nouveau toutes les `dureeGroupe` secondes de lecture passées sur le lieu ;
    /// la pause les arrête. Une fois toutes vues, elles recommencent tant qu'on y reste.
    private func pageDevant(_ i: ImagesAffichees, _ k: Int) -> Int {
        guard i.nombre > k else { return 0 }
        return Int((photosVues[i.id] ?? 0) / dureeGroupe(k))
    }

    private func photo(_ i: ImagesAffichees, _ k: Int, cote: CGFloat) -> some View {
        Group {
            if k < i.images.documents.count, let image = imagesPretes[Self.clePhoto(i.images.documents[k])] {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else if k >= i.images.documents.count, let url = i.images.url, let image = imagesPretes[Self.clePhoto(url)] {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else if k < i.images.documents.count {
                VignetteDocument(document: i.images.documents[k], cote: Self.definitionPhotos)
            } else if let url = i.images.url {
                AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: { Color.secondary.opacity(0.2) }
            }
        }
        .frame(width: cote, height: cote)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white, lineWidth: 4))
    }

    /// Les photos sont décodées à cette taille (en pixels) : nettes jusqu'à 300 points sur un écran Retina.
    private static let definitionPhotos = 640

    /// Les points à l'écran du parcours affiché (tracés, repères), resserrés le long des lignes droites :
    /// le nom et les photos se placent là où il y en a le moins.
    private func pointsAEviter(_ p: ParcoursJour, _ ecran: (CLLocationCoordinate2D) -> CGPoint?) -> [CGPoint] {
        var r: [CGPoint] = []
        func ligne(_ coords: [CLLocationCoordinate2D]) {
            guard !coords.isEmpty else { return }
            let pas = max(1, coords.count / 40)
            var indices = Array(stride(from: 0, to: coords.count, by: pas))
            if indices.last != coords.count - 1 { indices.append(coords.count - 1) }
            var precedent: CGPoint?
            for k in indices {
                guard let q = ecran(coords[k]) else { precedent = nil; continue }
                if let a = precedent {
                    let n = min(Int(hypot(q.x - a.x, q.y - a.y) / 12), 80)
                    if n > 1 {
                        for j in 1..<n {
                            let f = CGFloat(j) / CGFloat(n)
                            r.append(CGPoint(x: a.x + (q.x - a.x) * f, y: a.y + (q.y - a.y) * f))
                        }
                    }
                }
                r.append(q)
                precedent = q
            }
        }
        for m in p.morceaux where m.points.count > 1 {
            if m.trajet || (m.trajetSous && p.sousEtapesVisibles(p.arrets[m.arret], a: temps)) { ligne(m.points) }
        }
        // Les repères, et leur nom écrit dessous (sur une centaine de points de large).
        func repere(_ q: CGPoint) {
            r.append(q)
            for dx in stride(from: -50.0, through: 50.0, by: 25) { r.append(CGPoint(x: q.x + dx, y: q.y + 24)) }
        }
        for a in p.arrets {
            if let q = ecran(a.coordonnee) { repere(q) }
            if p.sousEtapesVisibles(a, a: temps) { a.sous.compactMap { ecran($0.coordonnee) }.forEach(repere) }
        }
        return r
    }

    private func icone(_ mode: ModeTransport?) -> some View {
        ZStack {
            Circle().fill(couleur)
                .frame(width: mode == nil ? 16 : 38, height: mode == nil ? 16 : 38)
                .overlay(Circle().stroke(.white, lineWidth: 3))
            if let mode {
                Image(systemName: mode.symbole)
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .transition(.scale.combined(with: .opacity))
                    .id(mode)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
        .animation(.spring(duration: 0.35), value: mode)
    }

    // MARK: Commandes

    private func commandes(_ p: ParcoursJour) -> some View {
        HStack(spacing: 12) {
            Button {
                if !lecture, temps >= p.fin - 0.5 { temps = p.debut }
                lecture.toggle()
            } label: {
                Image(systemName: lecture ? "pause.fill" : "play.fill")
                    .font(.title3.bold()).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(couleur, in: Circle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityLabel(lecture ? "Pause" : "Lecture")
            Text(Self.heure(temps))
                .font(.title2.bold().monospacedDigit())
                .frame(minWidth: 70, alignment: .leading)
                .contentTransition(.numericText())
            Slider(value: Binding(get: { temps }, set: { temps = $0; lecture = false }), in: p.debut...p.fin) { enCours in
                if enCours { lecture = false }
            }
            .tint(couleur)
            // ×1 → ×2 → ×0,5 → ×1… À vitesse normale, le bouton propose ×2.
            Button {
                facteur = facteur == 1 ? 2 : facteur == 2 ? 0.5 : 1
            } label: {
                Text(facteur == 0.5 ? "×0,5" : "×2")
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(facteur != 1 ? .white : couleur)
                    .frame(width: 52, height: 32)
                    .background(facteur != 1 ? couleur : couleur.opacity(0.15), in: Capsule())
                    .contentTransition(.numericText())
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.2), value: facteur)
            .accessibilityLabel(facteur == 1 ? "Accélérer deux fois" : facteur == 2 ? "Ralentir de moitié" : "Vitesse normale")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    static func heure(_ minutes: Double) -> String {
        let m = Int(minutes.rounded(.down)) % (24 * 60)
        return String(format: "%d:%02d", m / 60, m % 60)
    }

    // MARK: Météo

    /// La météo heure par heure au même endroit que la météo de la carte du jour : la carte résume ce que montre l'animation.
    /// Sans ce lieu, celle de l'étape la plus proche.
    private func meteoActuelle(_ p: ParcoursJour) -> [MeteoHeure] {
        if let lieuMeteoJour { return meteo.liste(lieuMeteoJour, jour: jour) }
        guard let position = p.position(a: temps) else { return [] }
        let lieux = p.lieuxMeteo
        guard let proche = lieux.min(by: { distance($0, position) < distance($1, position) }) else { return [] }
        return meteo.liste(proche, jour: jour)
    }

    /// Le ciel de l'heure au lieu où l'on est : ses couleurs, la hauteur du soleil et le temps qu'il fait.
    private func etatCiel(_ p: ParcoursJour) -> EtatCiel {
        let lieu = p.position(a: temps) ?? p.arrets.first?.coordonnee ?? CLLocationCoordinate2D()
        let instant = ParcoursJour.instant(jour, temps, zone: zone)
        let hauteur = Soleil.hauteur(instant, lieu)
        let actuelle = MeteoHoraire.a(instant, dans: meteoActuelle(p))
        let couleurs = Soleil.couleursCiel(hauteur: hauteur, gris: actuelle?.gris ?? 0)
        // La nuit, un ciel sans nuages n'est pas « ensoleillé ».
        let libelle = actuelle?.code == 0 && hauteur < -0.833 ? "Ciel dégagé" : actuelle?.libelle
        return EtatCiel(haut: couleurs.haut, bas: couleurs.bas, hauteur: hauteur, code: actuelle?.code,
                        temperature: actuelle?.temperature, libelle: libelle)
    }

    private func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dx = a.longitude - b.longitude, dy = a.latitude - b.latitude
        return dx * dx + dy * dy
    }

    // MARK: Lecture et caméra

    private func preparer() async {
        guard parcours == nil else { return }
        lieuMeteoJour = voyage.lieuMeteo(du: jour)
        let p = ParcoursJour.calculer(voyage: voyage, jour: jour)
        parcours = p
        pret = true
        guard let p else { return }
        temps = p.debut
        // On part de la première étape (ou de l'hôtel de la veille), de près.
        if let premier = p.arrets.first {
            camera = .region(MKCoordinateRegion(center: premier.coordonnee, latitudinalMeters: 1800, longitudinalMeters: 1800))
        }
        // On prépare tout avant de lancer la lecture (au plus 8 secondes : le reste arrivera pendant).
        preparation = true
        let debut = Date.now
        let travail = Task { @MainActor in
            async let routes: Void = chargerItineraires(p)
            async let ciel: Void = chargerMeteo(p)
            async let photos: Void = chargerPhotos(p)
            async let fonds: Void = chargerFondsDeCarte(p)
            _ = await (routes, ciel, photos, fonds)
            preparation = false
        }
        while preparation, Date.now.timeIntervalSince(debut) < 8, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let reste = 0.8 - Date.now.timeIntervalSince(debut)
        if reste > 0 { try? await Task.sleep(for: .seconds(reste)) }
        preparation = false
        if Task.isCancelled { travail.cancel(); return }
        lecture = true
    }

    /// Décode d'avance les photos qui s'afficheront : les deux premières de chaque lieu d'abord, puis les suivantes, qui défileront.
    private func chargerPhotos(_ p: ParcoursJour) async {
        let toutes = p.arrets.flatMap { [$0.images] + $0.sous.map(\.images) }
        let documents = toutes.flatMap { $0.documents.prefix(2) } + toutes.flatMap { $0.documents.dropFirst(2).prefix(18) }
        for d in documents {
            let cle = Self.clePhoto(d)
            guard imagesPretes[cle] == nil else { continue }
            let donnees = d.donnees, ext = d.extensionFichier, uid = d.uid
            let image = await Task.detached(priority: .userInitiated) {
                VignettesDocuments.image(de: donnees, extensionFichier: ext, cle: uid, cote: Self.definitionPhotos)
            }.value
            if let image { imagesPretes[cle] = image }
        }
        // Les lieux sans album : la photo en ligne.
        for images in toutes {
            if images.documents.isEmpty, let url = images.url, imagesPretes[Self.clePhoto(url)] == nil,
               let (donnees, _) = try? await URLSession.shared.data(from: url) {
                let image = await Task.detached(priority: .userInitiated) { PhotoAlbum.vignette(donnees, cle: url.absoluteString, cote: Self.definitionPhotos) }.value
                if let image { imagesPretes[Self.clePhoto(url)] = image }
            }
        }
    }

    /// Fait venir d'avance les fonds de carte des cadrages de la journée (ils restent ensuite en cache).
    private func chargerFondsDeCarte(_ p: ParcoursJour) async {
        var regions: [MKCoordinateRegion] = []
        for m in p.morceaux where m.trajet {
            var points = m.points
            if m.arret + 1 < p.arrets.count { points += p.arrets[m.arret + 1].sous.map(\.coordonnee) }
            if let r = ParcoursJour.region(points) { regions.append(r) }
        }
        for a in p.arrets where !a.sous.isEmpty {
            if let r = ParcoursJour.region([a.coordonnee] + a.sous.map(\.coordonnee)) { regions.append(r) }
        }
        let taille = tailleCarte.width > 0 ? tailleCarte : CGSize(width: 360, height: 480)
        for region in regions.prefix(16) {
            guard !Task.isCancelled else { return }
            let options = MKMapSnapshotter.Options()
            options.region = region
            options.size = taille
            options.pointOfInterestFilter = .excludingAll
            _ = try? await MKMapSnapshotter(options: options).start()
        }
    }

    private func chargerItineraires(_ p: ParcoursJour) async {
        for (a, b, mode) in p.aCharger { await Itineraires.shared.charger(a, b, mode) }
    }

    private func chargerMeteo(_ p: ParcoursJour) async {
        if let lieuMeteoJour { await meteo.charger(lieuMeteoJour, jour: jour); return }
        for lieu in p.lieuxMeteo { await meteo.charger(lieu, jour: jour) }
    }

    /// L'horloge de la lecture, calée sur l'affichage (60 images par seconde) : l'icône et la caméra avancent
    /// ensemble, à chaque image, du temps réellement écoulé.
    private var horloge: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !lecture && mouvement == nil)) { contexte in
            Color.clear.onChange(of: contexte.date) { _, date in tic(date) }
        }
        .allowsHitTesting(false)
    }

    private func tic(_ maintenant: Date) {
        // Après une image manquée, on ne saute pas : au plus 1/20 de seconde d'un coup.
        let dt = dernierTic.map { min(max(maintenant.timeIntervalSince($0), 0), 0.05) }
        dernierTic = maintenant
        if let m = mouvement {
            let (region, fini) = m.region(a: maintenant)
            var sansAnimation = Transaction()
            sansAnimation.disablesAnimations = true
            withTransaction(sansAnimation) { camera = .region(region) }
            if fini { mouvement = nil }
        }
        guard lecture, let dt, dt > 0, let p = parcours else { return }
        if let attente = parcoursEnAttente, ParcoursJour.memeTrace(p, attente, a: temps) {
            remplacer(par: attente)
        }
        // Les photos du lieu défilent en temps réel (par groupes quand plusieurs tiennent à l'écran).
        var photosAVoir: (vu: Double, total: Double)?
        if let images = imagesActuelles(p), images.nombre > 1 {
            let vu = (photosVues[images.id] ?? 0) + dt * facteur
            photosVues[images.id] = vu
            let groupe = aLaFois(images)
            photosAVoir = (vu, Double((images.nombre + groupe - 1) / groupe) * dureeGroupe(groupe))
        }
        // Le temps passé sur le transport en cours ; celui où des photos restent à voir ne compte pas.
        let photosEnCours = photosAVoir.map { $0.vu < $0.total } ?? false
        let k = p.indice(a: temps)
        if p.morceaux[k].bouge {
            if suiviTrajet?.morceau != k { suiviTrajet = SuiviTrajet(morceau: k) }
            if !photosEnCours { suiviTrajet?.ecoule += dt }
            suiviTrajet?.duree += dt
        }
        if approcher(p, dt: dt) { return }
        var avance = dt * p.vitesse * facteur
        // L'icône ne dépasse pas la vitesse maximale à l'écran : l'horloge ralentit pendant les trajets rapides.
        if let a = p.position(a: temps), let b = p.position(a: min(p.fin, temps + avance)),
           let r = regionVisible, r.span.longitudeDelta > 0, r.span.latitudeDelta > 0, tailleCarte.width > 0 {
            let dx = (b.longitude - a.longitude) / r.span.longitudeDelta * tailleCarte.width
            let dy = (b.latitude - a.latitude) / r.span.latitudeDelta * tailleCarte.height
            let ecran = (dx * dx + dy * dy).squareRoot()
            let permis = vitesseMax * facteur * dt
            if ecran > permis { avance *= permis / ecran }
        }
        let m = p.morceaux[k]
        // Un transport ne dure pas plus de `dureeMaxTrajet` secondes : l'icône accélère s'il le faut pour arriver à temps.
        // Tant que des photos restent à voir, il garde son allure, pour qu'on ait le temps de les regarder.
        if m.bouge, !photosEnCours, let suivi = suiviTrajet, suivi.morceau == k {
            let restant = max(dureeMaxTrajet / facteur - suivi.ecoule, 0.5)
            avance = max(avance, (m.fin - temps) / restant * dt)
        }
        // Ni moins de `dureeMinTrajet` secondes : sur un trajet très court, l'icône ralentit pour qu'on la voie avancer.
        if m.bouge, let suivi = suiviTrajet, suivi.morceau == k {
            let restant = dureeMinTrajet / facteur - suivi.duree
            if restant > dt { avance = min(avance, (m.fin - temps) / restant * dt) }
        }
        // Au moment de repartir d'un lieu, la lecture attend que ses photos aient toutes été vues.
        let depart = !m.bouge && (k + 1 >= p.morceaux.count || p.morceaux[k + 1].bouge)
        if depart, let photosAVoir, photosAVoir.vu < photosAVoir.total, temps + avance >= m.fin - 0.01 {
            avance = max(0, m.fin - 0.01 - temps)
        }
        if m.trajet { preparerApproche(p, k, allure: avance / dt) }
        temps = min(p.fin, temps + avance)
        if temps >= p.fin { lecture = false }
    }

    /// Ce que la caméra doit montrer : le trajet en cours (départ et arrivée), ou une étape et ses sous-étapes.
    private var cleCamera: String? { parcours.flatMap { cleCamera($0, a: temps) } }

    private func cleCamera(_ p: ParcoursJour, a t: Double) -> String? {
        guard !p.morceaux.isEmpty else { return nil }
        let i = p.indice(a: t)
        let m = p.morceaux[i]
        if m.trajet { return "t\(i)" }
        if p.sousEtapesVisibles(p.arrets[m.arret], a: t) { return "s\(m.arret)" }
        return nil
    }

    private func cadrer(_ cle: String?) {
        // Pendant une approche, c'est elle qui mène la caméra ; à l'arrivée, elle a déjà cadré l'étape.
        if approche != nil { return }
        if let cle, cle == approcheFaite { approcheFaite = nil; return }
        approcheFaite = nil
        guard let p = parcours, let cle, let region = regionCadrage(p, cle) else { return }
        animerCamera(vers: region)
    }

    private func regionCadrage(_ p: ParcoursJour, _ cle: String) -> MKCoordinateRegion? {
        guard let n = Int(cle.dropFirst()) else { return nil }
        var points: [CLLocationCoordinate2D] = []
        if cle.hasPrefix("t"), n < p.morceaux.count {
            let m = p.morceaux[n]
            points = m.points
            // L'étape d'arrivée et ses sous-étapes, si elle en a.
            if m.arret + 1 < p.arrets.count { points += p.arrets[m.arret + 1].sous.map(\.coordonnee) }
        } else if cle.hasPrefix("s"), n < p.arrets.count {
            points = [p.arrets[n].coordonnee] + p.arrets[n].sous.map(\.coordonnee)
        }
        return ParcoursJour.region(points)
    }

    /// En fin de trajet, vers une étape qui sera cadrée de près : quand il ne reste plus, à l'allure actuelle, que le temps
    /// d'un zoom, le zoom commence ; il s'achèvera quand l'icône se posera sur l'étape.
    private func preparerApproche(_ p: ParcoursJour, _ k: Int, allure: Double) {
        guard approche == nil, allure > 0, let depart = regionVisible else { return }
        let fin = p.morceaux[k].fin
        let reste = (fin - temps) / allure
        let dureeVoulue = dureeZoom / facteur
        guard reste <= dureeVoulue, fin > temps,
              let cle = cleCamera(p, a: fin + 0.01), cle.hasPrefix("s"), let cible = regionCadrage(p, cle) else { return }
        // Un trajet trop court pour un zoom entier : le zoom prend un peu plus, et l'icône ralentit d'autant.
        let duree = max(reste, dureeVoulue * 0.7)
        mouvement = nil
        approche = Approche(morceau: k, cle: cle, depart: depart, cible: cible, tDebut: temps, tFin: fin,
                            duree: duree, elan: min(allure * duree / (fin - temps), 3))
    }

    /// Une image de l'approche : l'icône avance d'abord à son allure, puis ralentit pour se poser sur l'étape
    /// à la fin du zoom ; la caméra glisse vers le cadrage de l'étape en gardant toujours l'icône à l'écran.
    /// Renvoie false s'il n'y a pas (ou plus) d'approche en cours.
    private func approcher(_ p: ParcoursJour, dt: Double) -> Bool {
        guard var a = approche else { return false }
        guard p.indice(a: temps) == a.morceau, temps >= a.tDebut - 0.01 else { approche = nil; return false }
        a.ecoule += dt
        let u = min(a.ecoule / a.duree, 1)
        // Courbe d'Hermite : départ à l'allure du trajet (elan), arrivée à vitesse nulle.
        let avancement = (u * u * u - 2 * u * u + u) * a.elan + (-2 * u * u * u + 3 * u * u)
        temps = min(a.tFin, a.tDebut + (a.tFin - a.tDebut) * avancement)
        var region = MouvementCamera.interpoler(a.depart, a.cible, MouvementCamera.douceur(u))
        if let icone = p.position(a: temps) { region = Self.inclure(icone, dans: region) }
        var sansAnimation = Transaction()
        sansAnimation.disablesAnimations = true
        withTransaction(sansAnimation) { camera = .region(region) }
        if u >= 1 {
            approche = nil
            approcheFaite = a.cle
        } else {
            approche = a
        }
        return true
    }

    /// La région agrandie juste assez pour que le point y soit, avec une marge d'un cinquième de sa taille.
    private static func inclure(_ q: CLLocationCoordinate2D, dans r: MKCoordinateRegion) -> MKCoordinateRegion {
        let mLat = r.span.latitudeDelta * 0.2, mLon = r.span.longitudeDelta * 0.2
        let minLat = min(r.center.latitude - r.span.latitudeDelta / 2, q.latitude - mLat)
        let maxLat = max(r.center.latitude + r.span.latitudeDelta / 2, q.latitude + mLat)
        let minLon = min(r.center.longitude - r.span.longitudeDelta / 2, q.longitude - mLon)
        let maxLon = max(r.center.longitude + r.span.longitudeDelta / 2, q.longitude + mLon)
        return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
                                  span: MKCoordinateSpan(latitudeDelta: maxLat - minLat, longitudeDelta: maxLon - minLon))
    }

    /// Mène la caméra jusqu'à la région en `dureeZoom` secondes, image par image (à chaque tic de l'horloge) :
    /// la carte de Plans ne respecte pas la durée d'une animation SwiftUI.
    private func animerCamera(vers arrivee: MKCoordinateRegion) {
        guard let depart = regionVisible else { camera = .region(arrivee); return }
        mouvement = MouvementCamera(depart: depart, arrivee: arrivee, debut: .now, duree: max(dureeZoom / facteur, 0.1))
    }
}

/// Un mouvement de la caméra d'une région à une autre : l'échelle change de façon régulière (interpolée
/// en logarithme), le centre glisse en même temps ; départ et arrivée en douceur.
private struct MouvementCamera {
    var depart: MKCoordinateRegion
    var arrivee: MKCoordinateRegion
    var debut: Date
    var duree: Double

    func region(a date: Date) -> (MKCoordinateRegion, fini: Bool) {
        let f = min(max(date.timeIntervalSince(debut) / duree, 0), 1)
        return (Self.interpoler(depart, arrivee, Self.douceur(f)), f >= 1)
    }

    /// Départ et arrivée en douceur.
    static func douceur(_ f: Double) -> Double { f < 0.5 ? 2 * f * f : 1 - pow(-2 * f + 2, 2) / 2 }

    static func interpoler(_ depart: MKCoordinateRegion, _ arrivee: MKCoordinateRegion, _ e: Double) -> MKCoordinateRegion {
        func melange(_ a: Double, _ b: Double) -> Double { a + (b - a) * e }
        func echelle(_ a: Double, _ b: Double) -> Double { exp(melange(log(max(a, 1e-6)), log(max(b, 1e-6)))) }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: melange(depart.center.latitude, arrivee.center.latitude),
                                           longitude: melange(depart.center.longitude, arrivee.center.longitude)),
            span: MKCoordinateSpan(latitudeDelta: echelle(depart.span.latitudeDelta, arrivee.span.latitudeDelta),
                                   longitudeDelta: echelle(depart.span.longitudeDelta, arrivee.span.longitudeDelta)))
    }
}

/// Le transport en cours (`morceau`) et le temps réel passé dessus : `ecoule` hors photos à regarder, `duree` en tout.
private struct SuiviTrajet {
    var morceau: Int
    var ecoule: Double = 0
    var duree: Double = 0
}

/// L'approche d'une étape cadrée de près, sur la fin du trajet `morceau` (de `tDebut` à `tFin`, en minutes de la journée),
/// en `duree` secondes réelles. `elan` : l'allure de l'icône au début, rapportée à l'allure moyenne de l'approche.
private struct Approche {
    var morceau: Int
    var cle: String
    var depart: MKCoordinateRegion
    var cible: MKCoordinateRegion
    var tDebut: Double
    var tFin: Double
    var duree: Double
    var elan: Double
    var ecoule: Double = 0
}

/// L'effet du titre : il apparaît en se précisant (flou, grossi, transparent → net) et disparaît de même.
private struct Apparition: ViewModifier {
    var part: Double
    var echelle: CGFloat
    func body(content: Content) -> some View {
        content
            .blur(radius: 12 * part)
            .opacity(1 - part)
            .scaleEffect(echelle)
    }
}

/// Les images montrées à un moment du parcours.
private struct ImagesAffichees {
    let id: String
    let images: ParcoursJour.Images
    let nombre: Int
}

/// Le défilement des photos : celle de devant glisse et tourne en s'effaçant, la suivante grandit en venant devant.
private struct Defilement: ViewModifier {
    var decalage: CGFloat
    var rotation: Double
    var echelle: CGFloat
    var opacite: Double
    func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(rotation))
            .scaleEffect(echelle)
            .offset(x: decalage)
            .opacity(opacite)
    }
}

/// L'emplacement choisi pour les photos d'une étape (`cle` : l'étape ou la sous-étape), parmi ceux des côtés de la carte.
private struct PlacePhotos: Equatable {
    var cle: String
    /// Les emplacements occupés, une photo chacun ; le premier est la place principale.
    var indices: [Int]
}

/// La carte du parcours : les tracés, les trajets finis, les repères des étapes et des sous-étapes.
/// Elle ne se redessine que si l'une de ces choses change (pas à chaque image de l'animation) : c'est ce qui rend la lecture fluide.
private struct CarteDuParcours: View, Equatable {
    let parcours: ParcoursJour
    let version: Int
    let finis: [Int]
    /// Les arrêts dont les sous-étapes sont affichées.
    let sousVisibles: [Int]
    /// La sous-étape où l'on est : [arrêt, sous-étape], vide sinon.
    let sousActive: [Int]
    let couleur: Color
    let couleurNuit: Color
    let camera: MapCameraPosition
    let nuit: Bool
    let changerCamera: (MapCameraPosition) -> Void
    let cameraBouge: (MKCoordinateRegion) -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.version == b.version && a.finis == b.finis && a.sousVisibles == b.sousVisibles && a.sousActive == b.sousActive
            && a.camera == b.camera && a.nuit == b.nuit && a.couleur == b.couleur && a.couleurNuit == b.couleurNuit
    }

    var body: some View {
        let p = parcours
        let traces = Array(p.morceaux.enumerated()).filter { $0.element.trajet && $0.element.points.count > 1 }
        Map(position: Binding(get: { camera }, set: changerCamera)) {
            ForEach(traces, id: \.offset) { _, m in
                MapPolyline(coordinates: m.points)
                    .stroke(couleur.opacity(0.3), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round, dash: m.mode == .avion ? [7, 6] : []))
            }
            ForEach(sousVisibles, id: \.self) { i in
                let sousTraces = p.morceaux.filter { $0.trajetSous && $0.arret == i && $0.points.count > 1 }
                ForEach(Array(sousTraces.enumerated()), id: \.offset) { _, m in
                    MapPolyline(coordinates: m.points)
                        .stroke(couleur.opacity(0.35), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [2, 5]))
                }
            }
            // Les trajets finis ; celui en cours est dessiné par-dessus la carte, avec l'icône : la carte n'a pas
            // à refaire un tracé à chaque image.
            ForEach(finis, id: \.self) { i in
                MapPolyline(coordinates: p.morceaux[i].points)
                    .stroke(couleur, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            ForEach(p.arrets) { a in
                Annotation(a.titre, coordinate: a.coordonnee) { repere(a) }
            }
            ForEach(Array(p.arrets.enumerated()), id: \.element.id) { i, a in
                let visibles = sousVisibles.contains(i)
                ForEach(Array(a.sous.enumerated()), id: \.element.id) { k, s in
                    Annotation(s.titre, coordinate: s.coordonnee) {
                        repereSous(s, visible: visibles, actif: sousActive == [i, k])
                    }
                    .annotationTitles(.hidden)
                }
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
        .onMapCameraChange(frequency: .continuous) { cameraBouge($0.region) }
    }

    private func repere(_ a: ParcoursJour.Arret) -> some View {
        Group {
            if let rang = a.rang {
                Text("\(rang)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
            } else {
                Image(systemName: a.symbole).font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            }
        }
        .frame(width: 24, height: 24)
        .background(a.genre == .hotel ? couleurNuit : couleur, in: Circle())
        .overlay(Circle().stroke(.white, lineWidth: 2))
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }

    private func repereSous(_ s: ParcoursJour.SousArret, visible: Bool, actif: Bool) -> some View {
        VStack(spacing: 2) {
            Text("\(s.rang)")
                .font(.system(size: 10, weight: .bold)).foregroundStyle(couleur)
                .frame(width: 20, height: 20)
                .background(.white, in: Circle())
                .overlay(Circle().stroke(couleur, lineWidth: 2))
                .scaleEffect(actif ? 1.3 : 1)
            Text(s.titre).font(.caption2.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(.regularMaterial, in: Capsule())
        }
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.2)
        .animation(.spring(duration: 0.4), value: visible)
        .animation(.spring(duration: 0.3), value: actif)
    }
}

private extension Color {
    static var fondParcours: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}

// MARK: - Météo animée

/// Le ciel de l'heure : ses couleurs, la hauteur du soleil, le temps qu'il fait (code WMO) et la température.
struct EtatCiel: Equatable {
    var haut: Color
    var bas: Color
    var hauteur: Double
    var code: Int?
    var temperature: Double?
    var libelle: String?
}


/// Le ciel du bandeau du haut : le même fond que les cartes des jours (soleil, nuages, pluie, brouillard, neige),
/// selon le temps de l'heure. Ne se redessine que si le temps change.
private struct CielBandeau: View, Equatable {
    let jour: Date
    let code: Int?

    var body: some View {
        if let code {
            FondMeteo(meteo: MeteoJour(date: jour, tMin: 0, tMax: 0, code: code))
        } else {
            LinearGradient(colors: [Color(red: 0.25, green: 0.50, blue: 0.84), Color(red: 0.40, green: 0.62, blue: 0.90)],
                           startPoint: .top, endPoint: .bottom)
        }
    }
}

/// Des étoiles qui paraissent dans le bandeau à la nuit tombée (toujours les mêmes).
private struct Etoiles: View {
    var body: some View {
        Canvas { ctx, taille in
            var etat: UInt64 = 0x9E37_79B9_7F4A_7C15
            func hasard() -> Double {
                etat = etat &* 6364136223846793005 &+ 1442695040888963407
                return Double((etat >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
            }
            let n = Int(taille.width * taille.height / 900)
            for _ in 0..<n {
                let r = 0.5 + hasard() * 1.1
                let x = hasard() * taille.width, y = hasard() * taille.height
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                         with: .color(.white.opacity(0.35 + hasard() * 0.55)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
