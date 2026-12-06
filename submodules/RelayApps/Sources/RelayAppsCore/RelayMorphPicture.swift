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
        content.frame = picture.offsetBy(dx: -shape.minX, dy: -shape.minY)
        self.addSubview(content)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// The shape the glass has now (animatable).
    func setShape(_ rect: CGRect, radius: CGFloat) {
        self.frame = rect
        self.layer.cornerRadius = max(0.0, min(radius, min(rect.width, rect.height) / 2.0))
        self.content.frame = self.pictureFrame.offsetBy(dx: -rect.minX, dy: -rect.minY)
    }

    /// Where the picture is now (animatable).
    func setPicture(_ rect: CGRect) {
        self.pictureFrame = rect
        self.content.frame = rect.offsetBy(dx: -self.frame.minX, dy: -self.frame.minY)
    }

    /// A picture without corners: an image filling its view.
    static func flat(_ image: UIImage) -> UIView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        return view
    }
}
