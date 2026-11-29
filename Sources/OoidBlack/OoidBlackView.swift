import ScreenSaver

// Ooid Black: a macOS screensaver that shows a black screen and nothing else.
// It fills once and never animates, so it costs no GPU and next to no CPU.
// Ooid carries it inside its .app and installs it from Settings. The @objc
// name is what the bundle's NSPrincipalClass points at.
@objc(OoidBlackView)
final class OoidBlackView: ScreenSaverView {
    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        // The engine still ticks animateOneFrame at this interval; it does nothing.
        animationTimeInterval = 3600
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var isOpaque: Bool { true }
    override func draw(_ rect: NSRect) {
        NSColor.black.setFill()
        rect.fill()
    }
    override func animateOneFrame() {}
}
