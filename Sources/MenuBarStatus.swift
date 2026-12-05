struct MenuBarStatus {
    let keyboardActive: Bool
    let scrollActive: Bool
    let gesturesActive: Bool

    var mouseActive: Bool { scrollActive || gesturesActive }

    func toolTip(localize: (String) -> String = L) -> String {
        var running: [String] = []
        if keyboardActive { running.append(localize("键盘改键")) }
        if scrollActive { running.append(localize("滚轮反转")) }
        if gesturesActive { running.append(localize("鼠标手势")) }
        let summary = running.isEmpty ? localize("暂无功能运行") : running.joined(separator: " · ")
        return "\(localize("键芒")) · \(summary)"
    }
}
