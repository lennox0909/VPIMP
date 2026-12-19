import QuartzCore
import SwiftUI
import UIKit

/// Hardware-accelerated CAMetalLayer view driven directly by libmpv (`vo=gpu-next` + MoltenVK + VideoToolbox).
final class MpvMetalContainerView: UIView {
    let metalLayer = CAMetalLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        metalLayer.contentsScale = 2.0
        layer.addSublayer(metalLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        CATransaction.commit()
    }
}

struct MpvVideoSurfaceView: UIViewRepresentable {
    let engine: MpvPlaybackEngine

    func makeUIView(context: Context) -> MpvMetalContainerView {
        let view = MpvMetalContainerView(frame: .zero)
        engine.attachMetalLayer(view.metalLayer)
        return view
    }

    func updateUIView(_ uiView: MpvMetalContainerView, context: Context) {
        engine.attachMetalLayer(uiView.metalLayer)
    }
}
