import UIKit

/// Whether the on-screen keyboard is showing, told from the keyboard's frame as UIKit reports it
/// (not from whether a hardware keyboard is attached: a simulator reports the Mac's keyboard as
/// attached while it shows the on-screen one too).
enum SoftwareKeyboard {
    /// Taller than the formatting bar (44 points) and iPadOS's small shortcuts bar shown with a
    /// hardware keyboard (about 70): the keys themselves are on screen.
    static let minimumHeight: CGFloat = 100

    /// `frame` (the keyboard's end frame, in screen coordinates) as it covers `screen`.
    static func isShown(keyboardFrame frame: CGRect, screen: CGRect) -> Bool {
        let visible = frame.intersection(screen)
        return !visible.isNull && visible.height > minimumHeight
    }
}

/// The formatting buttons that go with the on-screen keyboard.
///
/// On iPhone this view is the keyboard's accessory row: an input view in the keyboard's own style
/// (so it reads as part of the keyboard, with no edge between them), with Undo and Redo at the
/// leading end, the formatting buttons scrolling between, and Hide Keyboard at the trailing end.
/// It's 44 points tall, 36 where the height is compact (landscape), with smaller symbols. When
/// the buttons don't all fit, the side with more of them fades out, so it's plain there's more.
///
/// On iPad the same actions are groups in the keyboard's shortcuts bar (`inlineGroups`,
/// `blockGroups`), beside its own Undo, Redo and Paste; each group folds into one button when
/// the bar is short of room.
final class FormattingBar: UIInputView {
    private weak var editor: MarkdownEditorView?
    let scrollView = FadingScrollView()
    private let formats = UIStackView()
    private let leading = UIStackView()
    private let trailing = UIStackView()
    private var buttons: [UIButton] = []
    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: Self.regularHeight)
    private var undoButton: UIButton!
    private var redoButton: UIButton!

    static let regularHeight: CGFloat = 44
    static let compactHeight: CGFloat = 36

    init(editor: MarkdownEditorView) {
        self.editor = editor
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: Self.regularHeight), inputViewStyle: .keyboard)
        allowsSelfSizing = true // sized by its height constraint, below
        accessibilityIdentifier = "format.bar"

        undoButton = makeButton(symbol: "arrow.uturn.backward", title: L10n.text("Undo"), identifier: "format.undo") { [weak self] in
            self?.editor?.undoManager?.undo()
        }
        redoButton = makeButton(symbol: "arrow.uturn.forward", title: L10n.text("Redo"), identifier: "format.redo") { [weak self] in
            self?.editor?.undoManager?.redo()
        }
        let hide = makeButton(symbol: "keyboard.chevron.compact.down", title: L10n.text("Hide Keyboard"), identifier: "format.hideKeyboard") { [weak self] in
            _ = self?.editor?.resignFirstResponder()
        }
        for view in [leading, formats, trailing] {
            view.axis = .horizontal
            view.alignment = .fill
            view.spacing = 0
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        leading.addArrangedSubview(undoButton)
        leading.addArrangedSubview(redoButton)
        trailing.addArrangedSubview(hide)
        for action in FormattingAction.allCases {
            formats.addArrangedSubview(makeButton(symbol: action.symbol, title: action.title, identifier: action.identifier) { [weak self] in
                self?.editor?.apply(action)
            })
        }

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(formats)
        addSubview(leading)
        addSubview(scrollView)
        addSubview(trailing)
        let guide = safeAreaLayoutGuide // the notch side in landscape
        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 4),
            leading.topAnchor.constraint(equalTo: topAnchor),
            leading.bottomAnchor.constraint(equalTo: bottomAnchor),
            trailing.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -4),
            trailing.topAnchor.constraint(equalTo: topAnchor),
            trailing.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leading.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailing.leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            formats.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            formats.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            formats.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            formats.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            formats.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            // Centered when they all fit, scrolling when they don't.
            formats.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.widthAnchor),
        ])
        formats.distribution = .equalSpacing
        heightConstraint.priority = .defaultHigh + 1 // over the frame the keyboard gives it at first
        heightConstraint.isActive = true

        for name in [Notification.Name.NSUndoManagerCheckpoint, .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange,
                     UITextView.textDidChangeNotification] {
            // The editor's undo manager can be made after this, so object: nil, filtered in undoStateChanged.
            NotificationCenter.default.addObserver(self, selector: #selector(undoStateChanged(_:)), name: name, object: nil)
        }
        updateSize()
        updateUndoButtons()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Only this bar's editor and its undo manager: not other text views (Find's field) or documents.
    @objc private func undoStateChanged(_ notification: Notification) {
        guard let editor, let object = notification.object as AnyObject?,
              object === editor || object === editor.undoManager else { return }
        updateUndoButtons()
    }

    /// The editor's traits (this view's are the keyboard window's, which stay regular).
    private var isCompactHeight: Bool { (editor?.traitCollection ?? traitCollection).verticalSizeClass == .compact }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: isCompactHeight ? Self.compactHeight : Self.regularHeight)
    }

    func updateSize() {
        let height = isCompactHeight ? Self.compactHeight : Self.regularHeight
        heightConstraint.constant = height
        // The keyboard sizes its accessory from the frame too.
        if frame.height != height { frame.size.height = height }
        let symbols = UIImage.SymbolConfiguration(pointSize: isCompactHeight ? 15 : 17, weight: .regular)
        for button in buttons {
            button.configuration?.preferredSymbolConfigurationForImage = symbols
            button.constraints.filter { $0.identifier == "format.size" }.forEach { $0.constant = height }
        }
        invalidateIntrinsicContentSize()
    }

    private func makeButton(symbol: String, title: String, identifier: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol)
        configuration.baseForegroundColor = .label
        configuration.contentInsets = .zero
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = title
        button.accessibilityIdentifier = identifier
        button.largeContentTitle = title
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction())
        button.pointerStyleProvider = { button, _, _ in UIPointerStyle(effect: .highlight(UITargetedPreview(view: button))) }
        let width = button.widthAnchor.constraint(equalToConstant: Self.regularHeight)
        width.identifier = "format.size"
        width.isActive = true
        buttons.append(button)
        return button
    }

    @objc private func updateUndoButtons() {
        let undo = editor?.undoManager
        undoButton.isEnabled = undo?.canUndo == true
        redoButton.isEnabled = undo?.canRedo == true
    }

    // MARK: iPad shortcuts bar

    private func barItems(_ actions: [FormattingAction]) -> [UIBarButtonItem] {
        actions.map { action in
            let item = UIBarButtonItem(image: UIImage(systemName: action.symbol), primaryAction: UIAction { [weak self] _ in
                self?.editor?.apply(action)
            })
            item.accessibilityLabel = action.title
            item.accessibilityIdentifier = action.identifier
            return item
        }
    }

    /// Heading, Bold, Italic, Code, Link (folding into one "Formatting" button when short of room).
    lazy var inlineGroups: [UIBarButtonItemGroup] = {
        let representative = UIBarButtonItem(image: UIImage(systemName: "textformat"))
        representative.accessibilityLabel = L10n.text("Formatting")
        return [UIBarButtonItemGroup(barButtonItems: barItems([.heading, .bold, .italic, .code, .link]), representativeItem: representative)]
    }()

    /// The lists, Quote and Code Block (folding into one "Lists" button when short of room).
    lazy var blockGroups: [UIBarButtonItemGroup] = {
        let representative = UIBarButtonItem(image: UIImage(systemName: "list.bullet"))
        representative.accessibilityLabel = L10n.text("Lists")
        return [UIBarButtonItemGroup(barButtonItems: barItems([.bulletList, .numberedList, .task, .quote, .codeBlock]),
                                     representativeItem: representative)]
    }()
}

/// A row that scrolls sideways and fades its content out toward a side with more past it.
final class FadingScrollView: UIScrollView {
    /// How far in from such a side the fade reaches.
    static let fadeWidth: CGFloat = 28
    private let fade = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Whether there's content scrolled out of view past the left and the right side.
    var hiddenContent: (left: Bool, right: Bool) {
        let offset = contentOffset.x + adjustedContentInset.left
        let overflow = contentSize.width + adjustedContentInset.left + adjustedContentInset.right - bounds.width
        guard overflow > 0.5 else { return (false, false) }
        return (offset > 0.5, offset < overflow - 0.5)
    }

    // Runs on every scroll too: the mask moves with the bounds, so the fade stays at the sides.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        let hidden = hiddenContent
        let edge = min(Self.fadeWidth / bounds.width, 0.5)
        let opaque = UIColor.black.cgColor, clear = UIColor.clear.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        fade.colors = [hidden.left ? clear : opaque, opaque, opaque, hidden.right ? clear : opaque]
        fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        CATransaction.commit()
    }
}
