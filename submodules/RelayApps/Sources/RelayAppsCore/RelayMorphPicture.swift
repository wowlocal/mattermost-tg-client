import UIKit

/// A tile's picture while it flies (the expanded card, the full-screen morph): clipped to the same rounded rect as
/// the glass under it, at the same radius at every frame, so the tile is one shape. The picture itself sits at the
/// top of that shape at its own size (a widget's picture at the card's width); below it the glass shows.
///
/// The picture must have no corners of its own: a snapshot of a rounded tile scaled up has corners larger than the
/// shape's, and the glass showed in the gap (a double corner). `RelayMorphPicture.flat(_:)` makes such pictures.
final class RelayMorphPicture: UIView {
    let content: UIView
    /// The picture's rect in the superview's coordinates.
    private(set) var pictureFrame: CGRect

    init(content: UIView, shape: CGRect, radius: CGFloat, picture: CGRect) {
        self.content = content
        self.pictureFrame = picture
        super.init(frame: shape)
        self.clipsToBounds = true
        self.layer.cornerCurve = .continuous
        self.layer.cornerRadius = radius
        // Fades as one picture: with Relay's group opacity off (UIViewGroupOpacity NO) the icon's glyph, its own
        // rounded square, blended over the fading plate on its own and showed as a lighter chip.
        self.layer.allowsGroupOpacity = true
        self.isUserInteractionEnabled = false
        content.isUserInteractionEnabled = false
        content.layer.cornerRadius = 0.0
        content.transform = .identity
        // An icon's field fills the shape from the first frame (from the picture's rect it grew into the shape and
        // left a seam over the glass on the card's way back).
        content.frame = content is RelayMorphIconField ? CGRect(origin: .zero, size: shape.size) : picture.offsetBy(dx: -shape.minX, dy: -shape.minY)
        self.addSubview(content)
        // Laid out at the start shape now: an animation that began before the first layout moved the glyph from the
        // field's top-left corner (pinned there on the card's way back, then a snap to the middle).
        content.setNeedsLayout()
        content.layoutIfNeeded()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// An icon's field (`RelayMorphIconField`) fills the whole shape; a tile's picture keeps its own rect.
    private var fillsShape: Bool {
        return self.content is RelayMorphIconField
    }

    /// The shape the glass has now (animatable).
    func setShape(_ rect: CGRect, radius: CGFloat) {
        // An icon's plate a point larger all round: the app fading in under it (masked to the same shape) showed as a
        // thin ring at the edge.
        let rect = self.fillsShape ? rect.insetBy(dx: -1.0, dy: -1.0) : rect
        let radius = self.fillsShape ? radius + 1.0 : radius
        self.frame = rect
        self.layer.cornerRadius = max(0.0, min(radius, min(rect.width, rect.height) / 2.0))
        self.content.frame = self.fillsShape ? CGRect(origin: .zero, size: rect.size) : self.pictureFrame.offsetBy(dx: -rect.minX, dy: -rect.minY)
    }

    /// Where the picture is now (animatable).
    func setPicture(_ rect: CGRect) {
        self.pictureFrame = rect
        if !self.fillsShape {
            self.content.frame = rect.offsetBy(dx: -self.frame.minX, dy: -self.frame.minY)
        }
    }

    /// An icon's picture: its colour fills the whole shape, its glyph stays at the icon's size in the middle.
    static func iconField(color: UIColor, glyph: UIImage?, size: CGSize) -> UIView {
        let field = RelayMorphIconField(frame: CGRect(origin: .zero, size: size))
        field.backgroundColor = color
        field.glyphView.image = glyph
        return field
    }

    /// A picture without corners: the image fit to its view's width, top-aligned (never centre-cropped).
    static func flat(_ image: UIImage) -> UIView {
        let view = RelayFitWidthImageView()
        view.image = image
        view.clipsToBounds = true
        return view
    }
}

/// An image fit to the view's width and top-aligned, or, when that would overflow the view's height, fit to its height
/// (top-aligned, centred across): never cropped, never offset (a wide picture in a square, scaled to fill, lost both
/// sides: the drawer in TestFlight 32296). A picture of the tile's own shape fills it exactly.
final class RelayFitWidthImageView: UIView {
    private let imageView = UIImageView()

    var image: UIImage? {
        get { self.imageView.image }
        set {
            self.imageView.image = newValue
            self.setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.clipsToBounds = true
        self.isUserInteractionEnabled = false
        self.imageView.contentMode = .scaleToFill
        self.addSubview(self.imageView)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    enum Fit: String {
        /// The tile's own shape (within half a point).
        case exact
        case width
        case height
    }

    /// The image's frame in a view of `bounds`: full width at the top, or full height centred across.
    static func imageFrame(_ imageSize: CGSize, in bounds: CGRect) -> CGRect {
        return self.fit(imageSize, in: bounds).frame
    }

    static func fit(_ imageSize: CGSize, in bounds: CGRect) -> (frame: CGRect, fit: Fit) {
        guard imageSize.width > 0.0, imageSize.height > 0.0, bounds.width > 0.0, bounds.height > 0.0 else {
            return (bounds, .exact)
        }
        let height = bounds.width * imageSize.height / imageSize.width
        if abs(height - bounds.height) <= 0.5 {
            return (bounds, .exact)
        }
        if height <= bounds.height {
            return (CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: height), .width)
        }
        let width = bounds.height * imageSize.width / imageSize.height
        return (CGRect(x: bounds.minX + (bounds.width - width) / 2.0, y: bounds.minY, width: width, height: bounds.height), .height)
    }

    /// How the image is drawn now (exact, width, height; none without an image).
    var fitName: String {
        guard let image = self.imageView.image else {
            return "none"
        }
        return RelayFitWidthImageView.fit(image.size, in: self.bounds).fit.rawValue
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.imageView.frame = RelayFitWidthImageView.imageFrame(self.imageView.image?.size ?? .zero, in: self.bounds)
    }
}

/// The content of an icon's picture (`RelayMorphPicture.iconField`): the icon's colour, its glyph in the middle (the
/// icon's size at the start, up to 112 pt as the plate grows), and a spinner under it when the app takes longer than
/// 1 s to draw (a flat plate held for seconds read as stuck; at 0.6 s it showed just as most pages arrived), never once
/// the plate has started to fade.
final class RelayMorphIconField: UIView {
    let glyphView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var startSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.startSize = frame.size
        self.glyphView.contentMode = .scaleAspectFit
        self.addSubview(self.glyphView)
        self.spinner.color = .white
        self.spinner.hidesWhenStopped = true
        self.addSubview(self.spinner)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// The spinner once the plate has stopped growing (a slowed morph still grew at 1 s and showed it mid-growth);
    /// checked again every 0.25 s while it moves, never once it fades.
    private func startSpinnerWhenSettled(checks: Int) {
        guard self.window != nil, self.isFullyShown, checks < 40 else {
            return
        }
        let moving = [self.layer, self.superview?.layer].compactMap { $0 }.contains { !($0.animationKeys() ?? []).isEmpty }
        if moving || self.bounds.width <= 200.0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.startSpinnerWhenSettled(checks: checks + 1)
            }
            return
        }
        self.spinner.startAnimating()
    }

    /// Neither it nor any view above it is faded or fading (the plate→page fade started: no spinner then).
    private var isFullyShown: Bool {
        var view: UIView? = self
        while let current = view {
            let opacity = (current.layer.presentation() ?? current.layer).opacity
            if current.isHidden || current.alpha < 0.99 || opacity < 0.99 {
                return false
            }
            view = current.superview
        }
        return true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        let start = max(1.0, min(self.startSize.width, self.startSize.height))
        let side = min(max(start, min(bounds.width, bounds.height) * 0.22), 112.0)
        self.glyphView.frame = CGRect(x: floor((bounds.width - side) / 2.0), y: floor((bounds.height - side) / 2.0), width: side, height: side)
        self.spinner.center = CGPoint(x: bounds.midX, y: self.glyphView.frame.maxY + 28.0)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard self.window != nil else {
            self.spinner.stopAnimating()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.startSpinnerWhenSettled(checks: 0)
        }
    }
}
