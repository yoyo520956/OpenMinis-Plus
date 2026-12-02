//
//  MermaidDiagramAttachment.swift
//  Minis - markdown renderer module (Views/Chat/Markdown)
//
//  Layer: Attachments.
//
//  [feat-opencode-import] The block attachment for a ```mermaid fence: the
//  diagram source goes to MermaidDiagramRenderer (offscreen WKWebView) and the
//  resulting UIImage is shown in place of the code block.
//
//  Modelled on MathAttachment's outer contract — placeholder size first, async
//  render after, `onLoad` to refresh the host — but simpler: a diagram is
//  always a block, so there is no inline-baseline problem to solve.
//
//  The failure path matters more than the success path. A diagram that does
//  not parse is common (the model writes mermaid by hand), and an empty box
//  tells the user nothing. So a failed render falls back to showing the
//  diagram's own source text, and the chat still carries the model's intent.
//

import UIKit

final class MermaidDiagramAttachment: NSTextAttachment {
    let source: String
    private(set) var renderedImage: UIImage?
    private(set) var renderedSize: CGSize = .zero
    /// Set when mermaid refused the diagram. `image` then holds the fallback
    /// bitmap (a note plus the raw source), so nothing renders blank.
    private(set) var renderFailed = false
    var onLoad: (() -> Void)?
    private var didStartRender = false

    init(source: String) {
        self.source = source
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    /// Height of the placeholder before the bitmap lands. Deep enough that the
    /// chat does not jump a full diagram's worth when it arrives; shallow
    /// enough that a document with several diagrams does not reserve a screen
    /// of nothing.
    private static let placeholderHeight: CGFloat = 120

    /// Diagram text is monospaced-ish and small; the source fallback reuses the
    /// system font at the same size as a code block's body.
    private static let fallbackFontSize: CGFloat = 12

    // MARK: - Render

    /// Kicks the WebView render the first time TextKit asks for bounds. Safe to
    /// call repeatedly — the flag makes later calls no-ops.
    func beginRenderingIfNeeded() {
        guard renderedImage == nil, !renderFailed, !didStartRender else { return }
        didStartRender = true
        MermaidDiagramRenderer.shared.render(source: source) { [weak self] image, size in
            guard let self else { return }
            if let image, size != .zero {
                self.renderedImage = image
                self.renderedSize = size
                self.image = image
            } else {
                self.renderFailed = true
                self.image = Self.fallbackImage(for: self.source)
            }
            self.onLoad?()
        }
    }

    private static func fallbackImage(for source: String) -> UIImage {
        // Cap the source shown: a 200-line failed diagram should not produce a
        // 200-line grey box.
        let body = source.count > 1_200 ? String(source.prefix(1_200)) + "\n…" : source
        let text = "Diagram could not be rendered — showing its source:\n\n\(body)"
        let font = UIFont.monospacedSystemFont(ofSize: fallbackFontSize, weight: .regular)
        let maxWidth: CGFloat = 640
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.secondaryLabel
        ]
        let textSize = (text as NSString).boundingRect(
            with: CGSize(width: maxWidth - 24, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs,
            context: nil
        ).size
        let canvas = CGSize(width: min(maxWidth, ceil(textSize.width) + 24),
                            height: ceil(textSize.height) + 24)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        return UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            let rect = CGRect(origin: .zero, size: canvas).insetBy(dx: 12, dy: 12)
            (text as NSString).draw(in: rect, withAttributes: attrs)
        }
    }

    // MARK: - Layout

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        beginRenderingIfNeeded()

        let lineWidth = max(1, lineFrag.width)
        if let image = renderedImage {
            let w = image.size.width
            let h = image.size.height
            guard w > 0, h > 0 else {
                return CGRect(x: 0, y: 0, width: lineWidth, height: Self.placeholderHeight)
            }
            // Scale down to fit the line, never up: an over-wide diagram would
            // otherwise clip at the cell edge (the [T-math-overflow-wrap]
            // problem, solved the cheap way since a diagram has no baseline).
            let scale = min(1, lineWidth / w)
            return CGRect(x: 0, y: 0, width: w * scale, height: h * scale)
        }
        // Placeholder (or failed render: `image` already holds the fallback).
        return CGRect(x: 0, y: 0, width: lineWidth, height: Self.placeholderHeight)
    }

    // MARK: - View

    /// The attachment view. Mirrors the other block attachments: a plain
    /// container holding a UIImageView, so the host's view-reuse logic and the
    /// code-block view cache treat it like any other.
    func makeView(width: CGFloat) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = .clear

        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: container.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        if let image = image {
            imageView.image = image
        } else {
            // Placeholder tint so the chat shows a reserved band rather than
            // nothing at all while the WebView works.
            imageView.backgroundColor = UIColor.label.withAlphaComponent(0.05)
        }
        if renderFailed, let fallback = image {
            imageView.image = fallback
        }
        return container
    }
}