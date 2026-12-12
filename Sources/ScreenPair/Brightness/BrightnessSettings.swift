import AppKit

@MainActor final class BrightnessSettings: NSObject, NSWindowDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 378),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let popup = NSPopUpButton()
    private let method = NSSegmentedControl(labels: ["仅软件调光", "分段调光"], trackingMode: .selectOne, target: nil, action: nil)
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(labelWithString: "")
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
    private var softwareOnly: Bool { method.selectedSegment == 0 }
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

        label("调节方式", top: 88)
        method.setAccessibilityLabel("调节方式")
        method.target = self
        method.action = #selector(switchMethod)
        method.segmentDistribution = .fillEqually
        method.selectedSegment = 0
        place(method, x: 96, top: 82, width: 325, height: 30)
        label("最亮一档", top: 127, heading: true)
        label("最暗一档", top: 227, heading: true)
        let sliders = [backlight, bright, dark]
        for (index, top) in [154, 185, 255].enumerated() {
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
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        place(hint, x: 22, top: 284, width: 395, height: 20)

        func button(_ button: NSButton, _ title: String, _ action: Selector, x: CGFloat, width: CGFloat) {
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            place(button, x: x, top: 324, width: width, height: 32)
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
        hint.stringValue = ""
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
                self.method.selectedSegment = values.curve.mode == .software ? 0 : 1
                self.backlight.maxValue = Double(max(1, values.maximum ?? values.curve.maximumHardware))
                self.backlight.integerValue = min(values.curve.maximumHardware, Int(self.backlight.maxValue))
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
        method.isEnabled = enabled && values?.maximum != nil
        backlight.isEnabled = enabled && !softwareOnly
        bright.isEnabled = enabled
        dark.isEnabled = enabled
        defaults.isEnabled = enabled
        save.isEnabled = enabled
    }

    func levelChanged(_ level: Int, on uuid: UUID) {
        guard selection == uuid, let values else { return }
        self.values = BrightnessEditorValues(maximum: values.maximum, level: level, curve: values.curve)
        showLevel(level)
    }

    private func showLevel(_ level: Int) {
        detail.stringValue = "当前亮度 \(level) / 100  ·  F1 调暗，F2 调亮"
    }

    private func updateNumbers() {
        let needsRange = softwareOnly || backlight.integerValue == 0
        dark.doubleValue = min(dark.doubleValue.rounded(), bright.doubleValue.rounded() - (needsRange ? 1 : 0))
        backlight.isHidden = softwareOnly
        numbers[0].frame.origin.x = softwareOnly ? 96 : 355
        numbers[0].frame.size.width = softwareOnly ? 320 : 62
        numbers[0].alignment = softwareOnly ? .left : .right
        numbers[0].textColor = softwareOnly ? .secondaryLabelColor : .labelColor
        numbers[0].stringValue = softwareOnly ? "由显示器机身按键控制" : String(backlight.integerValue)
        numbers[1].stringValue = "\(bright.integerValue)%"
        numbers[2].stringValue = "\(dark.integerValue)%"
        if softwareOnly {
            hint.stringValue = "如果调节时屏幕会闪，建议用仅软件调光。"
        } else if curve.crossover == 0 {
            hint.stringValue = "白色上限保持不变，亮度键只调背光。"
        } else if curve.crossover == 100 {
            hint.stringValue = "背光保持在 0，亮度键只调白色输出。"
        } else {
            hint.stringValue = "调亮时先提高白色上限，超过 \(curve.crossover) 档后只调背光。"
        }
    }

    private var curve: BrightnessCurve {
        BrightnessCurve(maximumHardware: backlight.integerValue, lowWhite: dark.doubleValue / 100,
                        highWhite: bright.doubleValue / 100, mode: softwareOnly ? .software : .split)
    }

    @objc private func switchMethod() {
        guard let values, !saving else { return }
        if softwareOnly, dark.integerValue == bright.integerValue {
            dark.doubleValue = BrightnessCurve.defaultLowWhite * 100
        }
        setEnabled(true)
        updateNumbers()
        showLevel(values.level)
        worker?.preview(curve, level: values.level)
    }

    @objc private func slide(_ slider: NSSlider) {
        guard let values, !saving else { return }
        slider.doubleValue = slider.doubleValue.rounded()
        updateNumbers()
        let low = slider === dark
        let endpoint = low ? "最暗" : "最亮"
        detail.stringValue = "正在预览\(endpoint)一档 · 保存后回到 \(values.level) / 100"
        worker?.preview(curve, level: low ? 0 : 100)
    }

    @objc private func resetDefaults() {
        guard let values else { return }
        method.selectedSegment = 0
        backlight.integerValue = values.maximum ?? 0
        bright.integerValue = 100
        dark.doubleValue = BrightnessCurve.defaultLowWhite * 100
        switchMethod()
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
