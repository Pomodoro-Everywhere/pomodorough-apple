#if os(macOS)
import SwiftUI

extension EnvironmentValues {
    @Entry var macTodayLayout: MacTodayLayout?
}

/// Sizes the Mac Today screen so the dial and the plan fill the window.
/// Portrait windows stack them; other windows place them side by side.
struct MacTodayLayout: Equatable {
    let size: CGSize
    let taskCount: Int
    var hasTask = false

    private static let textSize = NSFont.systemFontSize
    private var rows: CGFloat { CGFloat(max(1, taskCount)) }

    var isStacked: Bool { size.height > size.width }

    /// Tall landscape windows have room for bigger timer controls.
    var isRoomy: Bool { !isStacked && size.height > Self.textSize * 45 }

    /// Row actions sit beside the title only where the title keeps a readable width.
    var showsInlineActions: Bool {
        isRoomy && size.width - timerColumnWidth > Self.textSize * 48
    }

    var dialWidth: CGFloat {
        // The task label needs its own band below the progress marks.
        let minimum = Self.textSize * (hasTask ? 16 : 10)
        if isStacked {
            let planHeight = Self.textSize * 22 + rows * Self.minimumRowHeight
            let preferred = min(size.height * 0.62, max(size.height * 0.45, size.height - planHeight))
            return min(size.width * 0.9, max(minimum, preferred))
        }
        // Narrow columns stack the timer buttons in two rows.
        let stacksControls = size.width * 0.47 < Self.textSize * 26
        let controlsHeight = Self.textSize * (isRoomy ? 9 : stacksControls ? 11.5 : 7)
        return min(size.width * 0.44, max(minimum, size.height - controlsHeight))
    }

    var timerColumnWidth: CGFloat {
        isStacked ? size.width : max(size.width * 0.47, dialWidth + Self.textSize * 3)
    }

    /// Small dials are narrower than a readable row of three buttons.
    var controlsWidth: CGFloat { max(dialWidth, timerColumnWidth * (isStacked ? 0.6 : 0.9)) }

    static let minimumRowHeight = textSize * 3

    /// Rows share the height left by the headers and the start field.
    var rowHeight: CGFloat {
        guard !isStacked else { return Self.minimumRowHeight }
        let shared = (size.height - Self.textSize * 20) / rows
        return max(Self.minimumRowHeight, min(size.height * 0.13, shared))
    }

    var titleSize: CGFloat { max(Self.textSize, rowHeight * 0.2) }
}
#endif
