import SwiftUI
import Combine
import RealityKit
import ARKit
import UniformTypeIdentifiers
import MessageUI

// SwiftUI wrapper for MFMailComposeViewController
struct MailView: UIViewControllerRepresentable {
    var recipient: String
    var subject: String
    var body: String
    var attachmentURL: URL?

    class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult,
                                   error: Error?) {
            controller.dismiss(animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        vc.setToRecipients([recipient])
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)

        if let url = attachmentURL, let data = try? Data(contentsOf: url) {
            vc.addAttachmentData(data, mimeType: "image/svg+xml", fileName: url.lastPathComponent)
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}
}

// Identifiable wrapper for alert(item:)
struct AlertMessage: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

struct ContentView: View {
    @StateObject private var scanner = FloorPlanScanner()
    @State private var mailAttachmentURL: URL?
    @State private var isShowingMail = false
    @State private var mailAlert: AlertMessage?

    var body: some View {
        ZStack(alignment: .bottom) {
            ARViewContainer(scanner: scanner)
                .edgesIgnoringSafeArea(.all)

            VStack {
                if !scanner.outlines.isEmpty {
                    FloorPlanOverlay(outlines: scanner.outlines)
                        .frame(height: 200)
                        .padding(.bottom, 100)
                }

                HStack {
                    Button(scanner.isScanning ? "Stop Scan" : "Start Scan") {
                        scanner.toggleScan()
                    }
                    .padding()
                    .background(Color.blue.opacity(0.7))
                    .foregroundColor(.white)
                    .cornerRadius(10)

                    Button("Export SVG") {
                        if let url = scanner.exportFloorPlan() {
                            mailAttachmentURL = url
                            if MFMailComposeViewController.canSendMail() {
                                isShowingMail = true
                            } else {
                                mailAlert = AlertMessage(message: "Mail services are not available on this device. The file was saved to: \(url.path)")
                            }
                        } else {
                            mailAlert = AlertMessage(message: "Export failed. No file to attach.")
                        }
                    }
                    .padding()
                    .background(Color.green.opacity(0.7))
                    .foregroundColor(.white)
                    .cornerRadius(10)
                }
                .padding(.bottom, 40)
            }
        }
        .sheet(isPresented: $isShowingMail) {
            if let url = mailAttachmentURL {
                MailView(
                    recipient: "kbisja@gmail.com",
                    subject: "Your Floor Plan Export",
                    body: "Attached is your floorplan SVG file.",
                    attachmentURL: url
                )
            } else {
                Text("No attachment available.")
            }
        }
        .alert(item: $mailAlert) { msg in
            Alert(title: Text("Export"),
                  message: Text(msg.message),
                  dismissButton: .default(Text("OK")))
        }
    }
}

struct ARViewContainer: UIViewRepresentable {
    @ObservedObject var scanner: FloorPlanScanner

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero)
        scanner.arView = arView

        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        arView.session.delegate = scanner

        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {}
}

class FloorPlanScanner: NSObject, ObservableObject, ARSessionDelegate {
    @Published var isScanning = false
    @Published var outlines: [[CGPoint]] = []
    weak var arView: ARView?

    struct PlaneData {
        let anchor: ARPlaneAnchor
        let type: String // "floor" or "wall"
        let points: [CGPoint]
    }

    private var detectedPlanes: [PlaneData] = []

    func toggleScan() {
        guard let arView else { return }

        if isScanning {
            isScanning = false
            arView.session.pause()
            print("🛑 Scan stopped")
        } else {
            outlines.removeAll()
            detectedPlanes.removeAll()

            let config = ARWorldTrackingConfiguration()
            config.planeDetection = [.horizontal, .vertical]
            arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
            arView.session.delegate = self

            isScanning = true
            print("✅ Scan started")
        }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        guard isScanning else { return }

        for anchor in anchors {
            if let planeAnchor = anchor as? ARPlaneAnchor {
                classifyAndAddPlane(planeAnchor)
            }
        }
    }

    private func classifyAndAddPlane(_ anchor: ARPlaneAnchor) {
        // Extract the 3D normal from the transform's Z column (drop the w component)
        let zCol = anchor.transform.columns.2
        let normal = simd_float3(zCol.x, zCol.y, zCol.z)
        let upVector = simd_float3(0, 1, 0)
        let dot = simd_dot(normal, upVector)

        let type: String
        if abs(dot) < 0.3 {
            type = "wall"
        } else {
            type = "floor"
        }

        let boundary = anchor.geometry.boundaryVertices
        guard !boundary.isEmpty else { return }

        // Convert boundary vertices from local to world space
        let transform = anchor.transform
        let worldPoints = boundary.map { vertex -> SIMD3<Float> in
            let local = SIMD4<Float>(vertex.x, 0, vertex.z, 1)
            let world = simd_mul(transform, local)
            return SIMD3<Float>(world.x, world.y, world.z)
        }

        // Compute center and order points around it (so polygon is not chaotic)
        let center = worldPoints.reduce(SIMD3<Float>(0,0,0), +) / Float(worldPoints.count)
        let ordered = worldPoints.sorted { a, b in
            let angleA = atan2(a.z - center.z, a.x - center.x)
            let angleB = atan2(b.z - center.z, b.x - center.x)
            return angleA < angleB
        }

        // Convert to 2D floor coordinates (x–z plane)
        let points2D = ordered.map { CGPoint(x: CGFloat(($0.x - center.x) * 100),
                                             y: CGFloat(($0.z - center.z) * 100)) }

        // Save only floor planes (optional: remove “if” if you want walls too)
        if type == "floor" {
            detectedPlanes.append(PlaneData(anchor: anchor, type: type, points: points2D))
            DispatchQueue.main.async {
                self.outlines.append(points2D)
            }
            print("📐 \(type.capitalized) plane added: \(points2D.count) points")
        }

        detectConnections()
    }

    private func detectConnections() {
        for i in 0..<detectedPlanes.count {
            for j in i+1..<detectedPlanes.count {
                let a = detectedPlanes[i]
                let b = detectedPlanes[j]

                if a.type == "floor" && b.type == "wall" {
                    let distance = simd_distance(a.anchor.transform.columns.3, b.anchor.transform.columns.3)
                    if distance < 0.2 {
                        print("🟩 Floor–Wall connection detected")
                    }
                } else if a.type == "wall" && b.type == "wall" {
                    let distance = simd_distance(a.anchor.transform.columns.3, b.anchor.transform.columns.3)
                    if distance < 0.5 {
                        print("🟨 Possible wall–object (furniture) near wall")
                    }
                }
            }
        }
    }

    @discardableResult
    func exportFloorPlan() -> URL? {
        guard !outlines.isEmpty else {
            print("⚠️ No floor plan to export.")
            return nil
        }

        var svg = "<svg xmlns='http://www.w3.org/2000/svg' width='1000' height='1000' viewBox='-500 -500 1000 1000'>"
        for outline in outlines {
            let path = outline.map { "\($0.x),\($0.y)" }.joined(separator: " ")
            svg += "<polygon points='\(path)' stroke='black' fill='none' stroke-width='2' />"
        }
        svg += "</svg>"

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("floorplan.svg")
        do {
            try svg.write(to: url, atomically: true, encoding: .utf8)
            print("✅ Exported floor plan to \(url.path)")
            return url
        } catch {
            print("❌ Export failed: \(error.localizedDescription)")
            return nil
        }
    }
}

struct FloorPlanOverlay: View {
    let outlines: [[CGPoint]]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(0..<outlines.count, id: \.self) { i in
                    Path { path in
                        guard let first = outlines[i].first else { return }
                        path.move(to: convert(first, in: geo.size))
                        for pt in outlines[i].dropFirst() {
                            path.addLine(to: convert(pt, in: geo.size))
                        }
                        path.closeSubpath()
                    }
                    .stroke(Color.blue, lineWidth: 2)
                }
            }
        }
    }

    private func convert(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let scale: CGFloat = 2.0
        let cx = size.width / 2
        let cy = size.height / 2
        return CGPoint(x: cx + point.x / scale, y: cy - point.y / scale)
    }
}
