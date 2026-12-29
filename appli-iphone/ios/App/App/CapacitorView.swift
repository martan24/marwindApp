import SwiftUI
import Capacitor

/// Ajoute aux modules npm ceux écrits pour Marwind dans ce dossier (Capacitor ne trouve pas seul les modules locaux).
class MarwindViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(AnchorAlarmPlugin())
        bridge?.registerPluginInstance(BoatWifiPlugin())
    }
}

public struct CapacitorView: UIViewControllerRepresentable {
    public func makeUIViewController(context: Context) -> CAPBridgeViewController {
        MarwindViewController()
    }

    public func updateUIViewController(_ vc: CAPBridgeViewController, context: Context) {}
}
