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
        self.isUserInteractionEnabled = false
        content.isUserInteractionEnabled = false
        content.layer.cornerRadius = 0.0
        content.transform = .identity
        // An icon's field fills the shape from the first frame (from the picture's rect it grew into the shape and
        // left a seam over the glass on the card's way back).
        content.frame = content is RelayMorphIconField ? CGRect(origin: .zero, size: shape.size) : picture.offsetBy(dx: -shape.minX, dy: -shape.minY)
        self.addSubview(content)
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
        let glyphView = UIImageView(image: glyph)
        glyphView.frame = field.bounds
        glyphView.contentMode = .scaleAspectFit
        glyphView.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        field.addSubview(glyphView)
        return field
    }

    /// A picture without corners: an image filling its view.
    static func flat(_ image: UIImage) -> UIView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        return view
    }
}

/// The content of an icon's picture (`RelayMorphPicture.iconField`).
final class RelayMorphIconField: UIView {
}
