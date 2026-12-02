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

final class CallQualityIndicator: UIView {

	static let barCount = 4

	var level: Int = 0 {
		didSet {
			if level != oldValue {
				setNeedsDisplay()
			}
		}
	}

	var barColor: UIColor = .white {
		didSet {
			setNeedsDisplay()
		}
	}

	static func level(forQuality quality: Float) -> Int {
		guard quality.isFinite, quality >= 1 else {
			return 0
		}
		return min(barCount, Int(quality.rounded(.down)))
	}

	override init(frame: CGRect) {
		super.init(frame: frame)
		setUp()
	}

	required init?(coder: NSCoder) {
		super.init(coder: coder)
		setUp()
	}

	private func setUp() {
		isOpaque = false
		backgroundColor = .clear
		contentMode = .redraw
		isAccessibilityElement = true
		accessibilityTraits = .button
		accessibilityLabel = Texts.get("call_stats_title")
	}

	override func draw(_ rect: CGRect) {
		let area = bounds.insetBy(dx: bounds.width * 0.2, dy: bounds.height * 0.22)
		guard area.width > 0, area.height > 0 else {
			return
		}
		let count = CGFloat(CallQualityIndicator.barCount)
		let gapRatio: CGFloat = 0.6
		let barWidth = area.width / (count + (count - 1) * gapRatio)
		let gap = barWidth * gapRatio
		let activeBars = min(max(level, 0), CallQualityIndicator.barCount)
		for index in 0..<CallQualityIndicator.barCount {
			let height = max(barWidth, area.height * CGFloat(index + 1) / count)
			let bar = CGRect(x: area.minX + CGFloat(index) * (barWidth + gap), y: area.maxY - height, width: barWidth, height: height)
			let path = UIBezierPath(roundedRect: bar, cornerRadius: barWidth / 2)
			barColor.withAlphaComponent(index < activeBars ? 1.0 : 0.3).setFill()
			path.fill()
		}
	}
}
