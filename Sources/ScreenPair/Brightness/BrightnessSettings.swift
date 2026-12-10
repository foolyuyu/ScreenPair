import AppKit

@MainActor final class BrightnessSettings: NSObject, NSWindowDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 338),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let popup = NSPopUpButton()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let backlight = NSSlider(), bright = NSSlider(), dark = NSSlider()
    private let numbers = (0..<3).map { _ in NSTextField(labelWithString: "—") }
    private let defaults = NSButton(), cancel = NSButton(), save = NSButton()
    private let controller: (UUID) -> MappingController
    private var displays: [BrightnessDisplay] = []
    private var selected: BrightnessDisplay?
    private var worker: MappingController?
    private var generation = 0
    private var values: BrightnessEditorValues?
    private var saving = false
    var selection: UUID? { selected?.uuid }
    var didClose: (() -> Void)?

    init(controller: @escaping (UUID) -> MappingController) {
        self.controller = controller
        super.init()
        window.title = "外接屏亮度"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        buildForm()
        setEnabled(false)
    }

    private func buildForm() {
        guard let content = window.contentView else { return }
        func place(_ view: NSView, x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat) {
            view.frame = NSRect(x: x, y: content.bounds.height - top - height, width: width, height: height)
            content.addSubview(view)
        }
        func label(_ text: String, top: CGFloat, heading: Bool = false) {
            let field = NSTextField(labelWithString: text)
            if heading { field.font = .boldSystemFont(ofSize: NSFont.systemFontSize) }
            place(field, x: 22, top: top, width: heading ? 390 : 72, height: 20)
        }
        label("显示器", top: 22)
        popup.target = self
        popup.action = #selector(selectDisplay)
        popup.setAccessibilityLabel("显示器")
        place(popup, x: 96, top: 16, width: 325, height: 30)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        place(detail, x: 99, top: 48, width: 318, height: 34)

        label("最亮一档", top: 87, heading: true)
        label("最暗一档", top: 187, heading: true)
        let sliders = [backlight, bright, dark]
        for (index, top) in [114, 145, 215].enumerated() {
            let text = index == 0 ? "背光" : "白色上限"
            label(text, top: CGFloat(top))
            let slider = sliders[index]
            slider.minValue = [0, 30, 10][index]
            slider.maxValue = 100
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(slide(_:))
            slider.setAccessibilityLabel((index == 2 ? "最暗一档" : "最亮一档") + text)
            place(slider, x: 96, top: CGFloat(top - 2), width: 256, height: 24)
            numbers[index].alignment = .right
            place(numbers[index], x: 355, top: CGFloat(top), width: 62, height: 20)
        }
        let hint = NSTextField(labelWithString: "最暗一档的背光固定为 0，再用白色上限继续压暗。")
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        place(hint, x: 22, top: 244, width: 395, height: 20)

        func button(_ button: NSButton, _ title: String, _ action: Selector, x: CGFloat, width: CGFloat) {
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            place(button, x: x, top: 284, width: width, height: 32)
        }
        button(defaults, "恢复默认", #selector(resetDefaults), x: 16, width: 92)
        button(cancel, "取消", #selector(close), x: 261, width: 78)
        button(save, "保存", #selector(saveMapping), x: 341, width: 82)
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        window.initialFirstResponder = popup
    }

    func show(on screen: NSScreen, displays: [BrightnessDisplay], preferred: UUID?) {
        update(displays: displays, preferred: selection ?? preferred)
        let frame = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func update(displays: [BrightnessDisplay], preferred: UUID?) {
        self.displays = displays
        popup.removeAllItems()
        for display in displays {
            popup.menu?.addItem(NSMenuItem(title: display.name, action: nil, keyEquivalent: ""))
        }
        if let index = displays.firstIndex(where: { $0.uuid == preferred }) { popup.selectItem(at: index) }
        else if !displays.isEmpty { popup.selectItem(at: 0) }
        popup.isEnabled = !displays.isEmpty && !saving
        let choice = displays.indices.contains(popup.indexOfSelectedItem) ? displays[popup.indexOfSelectedItem] : nil
        if choice != selected || choice == nil { selectDisplay() }
    }

    @objc private func selectDisplay() {
        generation += 1
        let version = generation
        worker?.cancel()
        worker = nil
        values = nil
        saving = false
        setEnabled(false)
        numbers.forEach { $0.stringValue = "—" }
        selected = displays.indices.contains(popup.indexOfSelectedItem) ? displays[popup.indexOfSelectedItem] : nil
        guard let selected else { detail.stringValue = "未连接外接显示器"; return }
        guard !selected.mirrored else { detail.stringValue = "不支持亮度调节：显示器正在镜像"; return }
        guard selected.profile != nil else { detail.stringValue = "不支持亮度调节：无法读取当前 ICC 描述文件"; return }
        detail.stringValue = "正在读取显示器的 DDC 背光范围…"
        let worker = controller(selected.uuid)
        self.worker = worker
        worker.begin(issue: { [weak self] message in
            guard let self, self.generation == version else { return }
            self.detail.stringValue = message
        }) { [weak self] result in
            guard let self, self.generation == version else { return }
            switch result {
            case .success(let values):
                self.values = values
                self.backlight.maxValue = Double(values.maximum)
                self.backlight.integerValue = min(values.curve.maximumHardware, values.maximum)
                self.bright.doubleValue = max(30, (values.curve.highWhite * 100).rounded())
                self.dark.doubleValue = max(10, (values.curve.lowWhite * 100).rounded())
                self.updateNumbers()
                self.showLevel(values.level)
                self.setEnabled(true)
            case .failure(let error):
                self.detail.stringValue = "不支持亮度调节：" + error.localizedDescription
            }
        }
    }

    private func setEnabled(_ enabled: Bool) {
        for control in [backlight, bright, dark] { control.isEnabled = enabled }
        defaults.isEnabled = enabled
        save.isEnabled = enabled
    }

    func levelChanged(_ level: Int, on uuid: UUID) {
        guard selection == uuid, let values else { return }
        self.values = BrightnessEditorValues(maximum: values.maximum, level: level, curve: values.curve)
        showLevel(level)
    }

    private func showLevel(_ level: Int) {
        detail.stringValue = "当前档位 \(level) · 机身按键与 F1/F2 共用这套刻度"
    }

    private func updateNumbers() {
        dark.doubleValue = min(dark.doubleValue.rounded(), bright.doubleValue.rounded())
        numbers[0].stringValue = String(backlight.integerValue)
        numbers[1].stringValue = "\(bright.integerValue)%"
        numbers[2].stringValue = "\(dark.integerValue)%"
    }

    private var curve: BrightnessCurve {
        BrightnessCurve(maximumHardware: backlight.integerValue, lowWhite: dark.doubleValue / 100, highWhite: bright.doubleValue / 100)
    }

    @objc private func slide(_ slider: NSSlider) {
        guard let values, !saving else { return }
        slider.doubleValue = slider.doubleValue.rounded()
        updateNumbers()
        showLevel(values.level)
        worker?.preview(curve, level: slider === dark ? 0 : 100)
    }

    @objc private func resetDefaults() {
        guard let values else { return }
        backlight.integerValue = values.maximum
        bright.integerValue = 100
        dark.integerValue = 100
        slide(bright)
    }

    @objc private func saveMapping() {
        guard let selected, values != nil, !saving else { return }
        let version = generation
        saving = true
        setEnabled(false)
        popup.isEnabled = false
        cancel.isEnabled = false
        worker?.save(curve, name: selected.name) { [weak self] result in
            guard let self, self.generation == version else { return }
            self.saving = false
            switch result {
            case .success:
                self.worker = nil
                self.close()
            case .failure(let error):
                self.detail.stringValue = "未能保存：" + error.localizedDescription
                self.setEnabled(true)
                self.popup.isEnabled = true
                self.cancel.isEnabled = true
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !saving }
    @objc func close() { window.close() }
    func windowWillClose(_ notification: Notification) {
        generation += 1
        worker?.cancel()
        worker = nil
        didClose?()
    }
}
