import UIKit

/// 「切换 Wi-Fi」面板：标题 + 说明 + 网络列表 + 管理预设 + 取消。
final class WiFiSwitcherSheet: UIViewController {
    struct Choice {
        let ssid: String
        let isCurrent: Bool
    }

    var choices: [Choice] = []
    var hint: String?
    var onPick: ((String) -> Void)?
    var onManage: (() -> Void)?

    private let dimView = UIView()
    private let card = UIView()
    private let content = UIStackView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        dimView.translatesAutoresizingMaskIntoConstraints = false
        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.30)
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))
        view.addSubview(dimView)

        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        view.addSubview(card)

        content.axis = .vertical
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)

        let title = UILabel()
        title.text = CWL("切换 Wi-Fi")
        title.font = .systemFont(ofSize: 20, weight: .bold)
        title.textColor = .label
        let subtitle = UILabel()
        subtitle.text = CWL("选一个网络，直接在 App 内连过去。")
        subtitle.font = .preferredFont(forTextStyle: .subheadline)
        subtitle.textColor = .secondaryLabel
        subtitle.numberOfLines = 0
        let header = UIStackView(arrangedSubviews: [title, subtitle])
        header.axis = .vertical
        header.spacing = 4
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 8, trailing: 4)
        content.addArrangedSubview(header)

        if choices.isEmpty, let hint {
            let label = UILabel()
            label.text = hint
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.numberOfLines = 0
            label.textAlignment = .center
            content.addArrangedSubview(label)
        }

        for choice in choices {
            let name = choice.isCurrent ? CWL("✓ {1}", [choice.ssid]) : choice.ssid
            content.addArrangedSubview(makeButton(title: name, accent: false) { [weak self] in
                guard let self else { return }
                let ssid = choice.ssid
                self.dismissSheet { self.onPick?(ssid) }
            })
        }

        content.addArrangedSubview(makeButton(title: CWL("管理 Wi-Fi 预设…"), accent: true) { [weak self] in
            guard let self else { return }
            self.dismissSheet { self.onManage?() }
        })
        content.addArrangedSubview(makeButton(title: CWL("取消"), accent: false) { [weak self] in
            self?.dismissSheet(nil)
        })

        NSLayoutConstraint.activate([
            dimView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dimView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dimView.topAnchor.constraint(equalTo: view.topAnchor),
            dimView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -52),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -18)
        ])
    }

    private func makeButton(title: String, accent: Bool, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.cornerStyle = .capsule
        config.baseBackgroundColor = accent ? ReceiverViewController.pandaBrandBlue : .tertiarySystemFill
        config.baseForegroundColor = accent ? .white : .label
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
        let button = UIButton(configuration: config)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        card.alpha = 0
        card.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.card.alpha = 1
            self.card.transform = .identity
        }
    }

    @objc private func close() { dismissSheet(nil) }

    private func dismissSheet(_ completion: (() -> Void)?) {
        UIView.animate(withDuration: 0.16, animations: {
            self.card.alpha = 0
            self.card.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
        }, completion: { _ in
            self.dismiss(animated: false, completion: completion)
        })
    }
}
