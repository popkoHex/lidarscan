import SwiftUI
import RoomPlan
import ARKit
import UIKit
import simd

/// Eén gescande ruimte binnen een woningscan. Alle ruimtes van één sessie delen hetzelfde
/// AR-assenstelsel, zodat ze in PrepPro meteen op de goede plek naast elkaar liggen.
struct ScannedRoom: Identifiable {
    let id = UUID()
    var name: String
    var story: Int
    let room: CapturedRoom
}

/// Ruimte(s) scannen met Apple RoomPlan: PDF, 3D-model (USDZ), plattegrond (PNG), maten (TXT)
/// en een woningbestand voor PrepPro (.preppro.json) met muren, deuren, ramen en objecten.
final class RoomController: NSObject, ObservableObject, RoomCaptureViewDelegate {
    // RoomCaptureViewDelegate vereist NSSecureCoding
    static var supportsSecureCoding: Bool { true }
    func encode(with coder: NSCoder) {}
    required init?(coder: NSCoder) { super.init() }
    override init() { super.init() }

    lazy var captureView: RoomCaptureView = {
        let v = RoomCaptureView(frame: .zero)
        v.delegate = self
        return v
    }()

    @Published var sessionActive = false // AR-sessie loopt (tussen ruimtes door blijft hij aan)
    @Published var isScanning = false
    @Published var isProcessing = false
    @Published var rooms: [ScannedRoom] = []
    @Published var planImage: UIImage?
    @Published var report = ""
    @Published var message = ""
    @Published var nextName = "Woonkamer"
    @Published var nextStory = 0

    var isSupported: Bool { RoomCaptureSession.isSupported }

    static let suggestions = ["Woonkamer", "Keuken", "Hal", "Toilet", "Badkamer", "Slaapkamer", "Overloop", "Berging", "Meterkast", "Zolder"]

    /// Nieuwe woning: lijst leeg, eerste ruimte scannen.
    func startHouse() {
        guard isSupported else {
            message = "RoomPlan wordt niet ondersteund op dit toestel."
            return
        }
        rooms = []
        planImage = nil
        report = ""
        message = ""
        scanNext()
    }

    /// Volgende ruimte in dezelfde sessie: de AR-sessie liep door, dus dezelfde coördinaten.
    func scanNext() {
        message = ""
        captureView.captureSession.run(configuration: RoomCaptureSession.Configuration())
        sessionActive = true
        isScanning = true
    }

    func stop() {
        guard isScanning else { return }
        // AR-sessie NIET pauzeren: dan houdt de volgende ruimte hetzelfde assenstelsel.
        captureView.captureSession.stop(pauseARSession: false)
        isScanning = false
        isProcessing = true
    }

    /// Helemaal klaar: camera uit.
    func endSession() {
        if isScanning { captureView.captureSession.stop() }
        captureView.captureSession.arSession.pause()
        isScanning = false
        sessionActive = false
    }

    // MARK: RoomCaptureViewDelegate

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
        true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        DispatchQueue.main.async {
            self.isProcessing = false
            if let error {
                self.message = "Fout: \(error.localizedDescription)"
            }
            self.rooms.append(ScannedRoom(name: self.nextName, story: self.nextStory, room: processedResult))
            self.report = RoomReport.text(for: processedResult)
            self.planImage = RoomReport.planImage(for: processedResult)
            // Volgende naam alvast voorstellen.
            let used = Set(self.rooms.map(\.name))
            self.nextName = Self.suggestions.first { !used.contains($0) } ?? "Ruimte \(self.rooms.count + 1)"
        }
    }

    // MARK: Opslaan

    func save() {
        guard let last = rooms.last else { return }
        let stamp = Storage.stamp()
        let base = "Kamer \(stamp)"
        do {
            try last.room.export(to: Storage.url(base + ".usdz"), exportOptions: .parametric)
            try report.write(to: Storage.url(base + " maten.txt"), atomically: true, encoding: .utf8)
            if let png = planImage?.pngData() {
                try png.write(to: Storage.url(base + " plattegrond.png"))
            }
            let pdf = RoomReport.pdf(plan: planImage, report: report)
            try pdf.write(to: Storage.url(base + ".pdf"))
            let house = "Woning \(stamp).preppro.json"
            try HouseExport.json(rooms).write(to: Storage.url(house))
            message = "Opgeslagen: ‘\(house)’ (\(rooms.count) \(rooms.count == 1 ? "ruimte" : "ruimtes"), voor PrepPro) en van de laatste ruimte PDF, USDZ, PNG en TXT."
            Haptics.notify(.success)
        } catch {
            message = "Opslaan mislukt: \(error.localizedDescription)"
        }
    }
}

/// Woningbestand voor PrepPro. Eigen, eenvoudig formaat (meters, y omhoog, AR-wereldcoördinaten):
/// per ruimte muren/deuren/ramen/openingen als lijnstukken op de vloer, en objecten (wastafel, toilet …).
enum HouseExport {
    static func d(_ v: Float) -> Double { (Double(v) * 1000).rounded() / 1000 }

    static func surface(_ s: CapturedRoom.Surface) -> [String: Any] {
        let t = s.transform
        let c = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let dir = simd_normalize(SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z))
        let half = s.dimensions.x / 2
        let a = c - dir * half, b = c + dir * half
        var out: [String: Any] = [
            "id": s.identifier.uuidString,
            "a": [d(a.x), d(a.z)],
            "b": [d(b.x), d(b.z)],
            "y0": d(c.y - s.dimensions.y / 2),
            "h": d(s.dimensions.y),
            "w": d(s.dimensions.x),
        ]
        if case .door(let isOpen) = s.category { out["open"] = isOpen }
        return out
    }

    static func object(_ o: CapturedRoom.Object) -> [String: Any] {
        let t = o.transform
        let c = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        return [
            "id": o.identifier.uuidString,
            "cat": String(describing: o.category),
            "c": [d(c.x), d(c.y), d(c.z)],
            "size": [d(o.dimensions.x), d(o.dimensions.y), d(o.dimensions.z)],
            "yaw": d(atan2(t.columns.0.z, t.columns.0.x)),
        ]
    }

    static func json(_ rooms: [ScannedRoom]) throws -> Data {
        let list: [[String: Any]] = rooms.map { r in
            [
                "name": r.name,
                "story": r.story,
                "walls": r.room.walls.map(surface),
                "doors": r.room.doors.map(surface),
                "windows": r.room.windows.map(surface),
                "openings": r.room.openings.map(surface),
                "objects": r.room.objects.map(object),
            ]
        }
        let root: [String: Any] = [
            "format": "preppro-roomplan",
            "version": 1,
            "app": "LiDAR Scan",
            "created": ISO8601DateFormatter().string(from: Date()),
            "rooms": list,
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}

enum RoomReport {

    /// A4-PDF met plattegrond en maten, handig voor offertes en de klant.
    static func pdf(plan: UIImage?, report: String) -> Data {
        let page = CGRect(x: 0, y: 0, width: 595, height: 842)
        let margin: CGFloat = 40
        let renderer = UIGraphicsPDFRenderer(bounds: page)
        return renderer.pdfData { ctx in
            ctx.beginPage()
            var y = margin
            if let plan {
                let maxW = page.width - 2 * margin
                let maxH: CGFloat = 470
                let ratio = min(maxW / plan.size.width, maxH / plan.size.height)
                let size = CGSize(width: plan.size.width * ratio, height: plan.size.height * ratio)
                plan.draw(in: CGRect(x: (page.width - size.width) / 2, y: y, width: size.width, height: size.height))
                y += size.height + 20
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                .foregroundColor: UIColor.black
            ]
            let lineH: CGFloat = 14
            for line in report.components(separatedBy: "\n") {
                if y + lineH > page.height - margin {
                    ctx.beginPage()
                    y = margin
                }
                NSString(string: line).draw(at: CGPoint(x: margin, y: y), withAttributes: attrs)
                y += lineH
            }
        }
    }

    static func cm(_ m: Float) -> String { String(format: "%.0f cm", m * 100) }

    static func floorArea(_ room: CapturedRoom) -> Float? {
        guard let floor = room.floors.first else { return nil }
        let pts = floor.polygonCorners
        guard pts.count >= 3 else {
            let d = floor.dimensions
            return d.x * max(d.y, d.z)
        }
        // Schoenveter-formule; vlak kan in x/y of x/z liggen, neem de grootste.
        func shoelace(_ a: (SIMD3<Float>) -> Float, _ b: (SIMD3<Float>) -> Float) -> Float {
            var s: Float = 0
            for i in 0..<pts.count {
                let p = pts[i], q = pts[(i + 1) % pts.count]
                s += a(p) * b(q) - a(q) * b(p)
            }
            return abs(s) / 2
        }
        return max(shoelace({ $0.x }, { $0.y }), shoelace({ $0.x }, { $0.z }))
    }

    static func text(for room: CapturedRoom) -> String {
        var lines: [String] = ["KAMERSCAN – \(Storage.stamp())", ""]

        if let a = floorArea(room) {
            lines.append(String(format: "Vloeroppervlak: %.2f m²", a))
        }
        let wallArea = room.walls.reduce(Float(0)) { $0 + $1.dimensions.x * $1.dimensions.y }
        let openingArea = (room.doors + room.windows + room.openings)
            .reduce(Float(0)) { $0 + $1.dimensions.x * $1.dimensions.y }
        lines.append(String(format: "Wandoppervlak bruto: %.2f m²", wallArea))
        lines.append(String(format: "Wandoppervlak netto (zonder deuren/ramen): %.2f m²",
                            max(0, wallArea - openingArea)))
        if let h = room.walls.map({ $0.dimensions.y }).max() {
            lines.append("Plafondhoogte (max wand): \(cm(h))")
        }
        lines.append("")

        lines.append("MUREN (\(room.walls.count))")
        for (i, w) in room.walls.enumerated() {
            lines.append("  Muur \(i + 1): \(cm(w.dimensions.x)) breed × \(cm(w.dimensions.y)) hoog")
        }
        lines.append("DEUREN (\(room.doors.count))")
        for (i, d) in room.doors.enumerated() {
            lines.append("  Deur \(i + 1): \(cm(d.dimensions.x)) × \(cm(d.dimensions.y))")
        }
        lines.append("RAMEN (\(room.windows.count))")
        for (i, w) in room.windows.enumerated() {
            lines.append("  Raam \(i + 1): \(cm(w.dimensions.x)) × \(cm(w.dimensions.y))")
        }
        lines.append("OPENINGEN (\(room.openings.count))")
        for (i, o) in room.openings.enumerated() {
            lines.append("  Opening \(i + 1): \(cm(o.dimensions.x)) × \(cm(o.dimensions.y))")
        }
        lines.append("OBJECTEN (\(room.objects.count))")
        for o in room.objects {
            let d = o.dimensions
            lines.append("  \(String(describing: o.category)): \(cm(d.x)) × \(cm(d.z)) × \(cm(d.y)) (b×d×h)")
        }
        return lines.joined(separator: "\n")
    }

    /// Bovenaanzicht van de muren, deuren en ramen met maten.
    static func planImage(for room: CapturedRoom) -> UIImage? {
        typealias Seg = (a: CGPoint, b: CGPoint, len: Float)

        func segment(_ s: CapturedRoom.Surface) -> Seg {
            let t = s.transform
            let c = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let dir = simd_normalize(SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z))
            let half = s.dimensions.x / 2
            let p1 = c - dir * half, p2 = c + dir * half
            return (CGPoint(x: CGFloat(p1.x), y: CGFloat(p1.z)),
                    CGPoint(x: CGFloat(p2.x), y: CGFloat(p2.z)),
                    s.dimensions.x)
        }

        let walls = room.walls.map(segment)
        guard !walls.isEmpty else { return nil }
        let doors = room.doors.map(segment)
        let windows = room.windows.map(segment)
        let openings = room.openings.map(segment)

        let all = walls.flatMap { [$0.a, $0.b] }
        let minX = all.map(\.x).min()!, maxX = all.map(\.x).max()!
        let minY = all.map(\.y).min()!, maxY = all.map(\.y).max()!
        let w = max(maxX - minX, 0.5), h = max(maxY - minY, 0.5)

        let canvas: CGFloat = 1600
        let margin: CGFloat = 140
        let scale = (canvas - 2 * margin) / max(w, h)
        let size = CGSize(width: w * scale + 2 * margin, height: h * scale + 2 * margin + 80)

        func map(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (p.x - minX) * scale + margin, y: (p.y - minY) * scale + margin + 80)
        }

        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let g = ctx.cgContext
            UIColor.white.setFill()
            g.fill(CGRect(origin: .zero, size: size))
            g.setLineCap(.round)

            func draw(_ segs: [Seg], color: UIColor, width: CGFloat) {
                g.setStrokeColor(color.cgColor)
                g.setLineWidth(width)
                for s in segs {
                    g.move(to: map(s.a))
                    g.addLine(to: map(s.b))
                    g.strokePath()
                }
            }

            draw(walls, color: .black, width: 10)
            draw(openings, color: .white, width: 12)
            draw(doors, color: .systemOrange, width: 12)
            draw(windows, color: .systemBlue, width: 12)

            // Maatlabels bij de muren
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 30, weight: .semibold),
                .foregroundColor: UIColor.darkGray,
                .backgroundColor: UIColor.white.withAlphaComponent(0.85)
            ]
            for s in walls {
                let m = CGPoint(x: (s.a.x + s.b.x) / 2, y: (s.a.y + s.b.y) / 2)
                let p = map(m)
                let str = NSString(string: cm(s.len))
                let sz = str.size(withAttributes: attrs)
                str.draw(at: CGPoint(x: p.x - sz.width / 2, y: p.y - sz.height / 2), withAttributes: attrs)
            }

            // Titel + legenda + schaalbalk 1 m
            let title: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 36, weight: .bold),
                .foregroundColor: UIColor.black
            ]
            var head = "Plattegrond"
            if let a = floorArea(room) { head += String(format: " – %.2f m²", a) }
            NSString(string: head).draw(at: CGPoint(x: 40, y: 24), withAttributes: title)

            let small: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24),
                .foregroundColor: UIColor.darkGray
            ]
            NSString(string: "Oranje = deur, blauw = raam").draw(at: CGPoint(x: 40, y: size.height - 50),
                                                                   withAttributes: small)
            let barY = size.height - 70
            let barX = size.width - 40 - scale
            g.setStrokeColor(UIColor.black.cgColor)
            g.setLineWidth(4)
            g.move(to: CGPoint(x: barX, y: barY))
            g.addLine(to: CGPoint(x: barX + scale, y: barY))
            g.strokePath()
            NSString(string: "1 m").draw(at: CGPoint(x: barX + scale / 2 - 20, y: barY + 6), withAttributes: small)
        }
    }
}

struct RoomCaptureContainer: UIViewRepresentable {
    let controller: RoomController
    func makeUIView(context: Context) -> RoomCaptureView { controller.captureView }
    func updateUIView(_ uiView: RoomCaptureView, context: Context) {}
}

struct RoomScreen: View {
    @StateObject private var c = RoomController()

    var body: some View {
        ZStack {
            // De scanweergave blijft tussen ruimtes in beeld (onder het resultaat), zodat de AR-sessie doorloopt.
            if c.sessionActive {
                RoomCaptureContainer(controller: c).ignoresSafeArea()
            }
            if c.isScanning || c.isProcessing {
                VStack {
                    Spacer()
                    if !c.message.isEmpty { Text(c.message).font(.footnote).padding(8) }
                    if c.isProcessing {
                        ProgressView("Plattegrond maken…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    } else {
                        Text("\(c.nextName) · \(c.nextStory == 0 ? "begane grond" : "verdieping \(c.nextStory)")")
                            .font(.footnote.bold()).padding(6).background(.regularMaterial, in: Capsule())
                        PillButton(title: "Klaar met deze ruimte", systemImage: "checkmark.circle", tint: .green) { c.stop() }
                    }
                }
                .padding()
            } else if c.rooms.isEmpty {
                intro
            } else {
                result
            }
        }
        .onDisappear { if c.sessionActive { c.endSession() } }
    }

    private var namePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Naam van de ruimte", text: $c.nextName)
                .textFieldStyle(.roundedBorder)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(RoomController.suggestions, id: \.self) { s in
                        Button(s) { c.nextName = s }
                            .buttonStyle(.bordered)
                            .tint(c.nextName == s ? .blue : .gray)
                    }
                }
            }
            Stepper(c.nextStory == 0 ? "Begane grond" : "Verdieping \(c.nextStory)", value: $c.nextStory, in: 0...4)
        }
    }

    private var intro: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "square.split.bottomrightquarter")
                    .font(.system(size: 60))
                Text("Kamer of woning scannen").font(.title2.bold())
                Text("Scan ruimte voor ruimte in één keer. Loop tussen de ruimtes rustig door met de telefoon omhoog, dan komen ze in PrepPro op de goede plek naast elkaar. Richt op muren, deuren, ramen, wastafel en toilet.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                namePicker
                if !c.message.isEmpty { Text(c.message).font(.footnote) }
                PillButton(title: "Start eerste ruimte", systemImage: "play.circle", tint: .blue) { c.startHouse() }
            }
            .padding()
        }
        .background(Color(.systemBackground))
    }

    private var result: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Woningscan").font(.title2.bold())
                ForEach($c.rooms) { $r in
                    HStack {
                        TextField("Naam", text: $r.name).textFieldStyle(.roundedBorder)
                        Stepper(r.story == 0 ? "BG" : "V\(r.story)", value: $r.story, in: 0...4).fixedSize()
                    }
                    Text("\(r.room.walls.count) muren · \(r.room.doors.count) deuren · \(r.room.windows.count) ramen · \(r.room.objects.count) objecten")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let img = c.planImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                Divider()
                Text("Volgende ruimte").font(.headline)
                namePicker
                if !c.message.isEmpty { Text(c.message).foregroundStyle(.green) }
                HStack {
                    PillButton(title: "Volgende ruimte", systemImage: "plus.circle", tint: .blue) { c.scanNext() }
                    PillButton(title: "Opslaan", systemImage: "square.and.arrow.down", tint: .green) { c.save() }
                }
                Button("Klaar, camera uit") { c.endSession() }
                    .disabled(!c.sessionActive)
                Button("Nieuwe woning beginnen", role: .destructive) {
                    c.endSession()
                    c.rooms = []
                    c.message = ""
                }
                DisclosureGroup("Maten laatste ruimte") {
                    Text(c.report)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
            .padding()
        }
        .background(Color(.systemBackground))
    }
}
