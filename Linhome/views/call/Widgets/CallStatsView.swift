/*
* Copyright (c) 2010-2026 Belledonne Communications SARL.
*
* This file is part of linhome
*
* This program is free software: you can redistribute it and/or modify
* it under the terms of the GNU General Public License as published by
* the Free Software Foundation, either version 3 of the License, or
* (at your option) any later version.
*
* This program is distributed in the hope that it will be useful,
* but WITHOUT ANY WARRANTY; without even the implied warranty of
* MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
* GNU General Public License for more details.
*
* You should have received a copy of the GNU General Public License
* along with this program. If not, see <http://www.gnu.org/licenses/>.
*/

import UIKit
import SnapKit
import linphonesw

final class CallStatsView: UIViewController {

	private static let finishedStates: [Call.State] = [.End, .Error, .Released]

	private let callViewModel: CallViewModel
	private let scrollView = UIScrollView()
	private let stack = UIStackView()
	private var statsObserver: MutableLiveDataOnChangeClosure<CallStatsSummary>?
	private var stateObserver: MutableLiveDataOnChangeClosure<Call.State>?

	init(callViewModel: CallViewModel) {
		self.callViewModel = callViewModel
		super.init(nibName: nil, bundle: nil)
		modalPresentationStyle = .pageSheet
		if let sheet = sheetPresentationController {
			sheet.detents = [.medium(), .large()]
			sheet.prefersGrabberVisible = true
			sheet.prefersScrollingExpandsWhenScrolledToEdge = false
		}
	}

	required init?(coder: NSCoder) {
		return nil
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		view.backgroundColor = Theme.getColor("color_j")
		view.addSubview(scrollView)
		scrollView.alwaysBounceVertical = false
		scrollView.snp.makeConstraints { make in
			make.edges.equalTo(view.safeAreaLayoutGuide)
		}
		stack.axis = .vertical
		stack.alignment = .fill
		stack.spacing = 10
		scrollView.addSubview(stack)
		stack.snp.makeConstraints { make in
			make.top.equalToSuperview().offset(30)
			make.bottom.equalToSuperview().offset(-20)
			make.left.right.equalToSuperview().inset(20)
			make.width.equalTo(scrollView.snp.width).offset(-40)
		}
	}

	override func viewWillAppear(_ animated: Bool) {
		super.viewWillAppear(animated)
		callViewModel.refreshStats()
		render(callViewModel.callStats.value ?? CallStatsSummary())
		if statsObserver == nil {
			let observer = MutableLiveDataOnChangeClosure<CallStatsSummary>({ [weak self] summary in
				self?.render(summary ?? CallStatsSummary())
			})
			statsObserver = observer
			callViewModel.callStats.addObserver(observer: observer)
		}
		if stateObserver == nil {
			let observer = MutableLiveDataOnChangeClosure<Call.State>({ [weak self] state in
				guard let state = state, CallStatsView.finishedStates.contains(state) else {
					return
				}
				self?.close()
			})
			stateObserver = observer
			callViewModel.callState.addObserver(observer: observer)
		}
		if let state = callViewModel.callState.value, CallStatsView.finishedStates.contains(state) {
			close()
		}
	}

	override func viewDidDisappear(_ animated: Bool) {
		super.viewDidDisappear(animated)
		stopObserving()
	}

	func close() {
		stopObserving()
		if presentingViewController != nil && !isBeingDismissed {
			dismiss(animated: true)
		}
	}

	private func stopObserving() {
		statsObserver.map { callViewModel.callStats.removeObserver(observer: $0) }
		statsObserver = nil
		stateObserver.map { callViewModel.callState.removeObserver(observer: $0) }
		stateObserver = nil
	}

	private func render(_ summary: CallStatsSummary) {
		guard isViewLoaded else {
			return
		}
		stack.arrangedSubviews.forEach {
			stack.removeArrangedSubview($0)
			$0.removeFromSuperview()
		}
		addLabel(style: "call_stats_title", text: Texts.get("call_stats_title"), spacingAfter: 20)
		addSection(titleKey: "call_stats_audio", lines: summary.audio)
		if summary.videoActive && !summary.video.isEmpty {
			addSection(titleKey: "call_stats_video", lines: summary.video)
		}
	}

	private func addSection(titleKey: String, lines: [String]) {
		addLabel(style: "call_stats_section", text: Texts.get(titleKey), spacingAfter: 10)
		lines.enumerated().forEach { index, line in
			addLabel(style: "call_stats_value", text: line, spacingAfter: index == lines.count - 1 ? 25 : 10)
		}
	}

	private func addLabel(style: String, text: String, spacingAfter: CGFloat) {
		let label = UILabel()
		label.prepare(styleKey: style, text: text)
		label.numberOfLines = 0
		label.textAlignment = .center
		stack.addArrangedSubview(label)
		stack.setCustomSpacing(spacingAfter, after: label)
	}
}
