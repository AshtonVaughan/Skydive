import AppKit
import CoreText
import ImageIO
import MachCore
import Metal

/// All labels, images and AX rows below are synthetic. No desktop contents
/// are printed or posted and no live controls are activated.
func checkObserver() async throws {
    let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
    let context = DesktopContext(appPID: getpid(), windowID: 42, frame: bounds,
                                 title: "Workspace", appName: "Fixture", appBundleId: "test.fixture")
    let observer = UniversalAppObserver()
    typealias Node = UniversalAppObserver.Node
    let handle = AXUIElementCreateApplication(getpid())
    func row(_ role: String, _ label: String, _ x: Int, value: String? = nil,
             focus: Bool = false, enabled: Bool = true, secure: Bool = false) -> Node {
        let item = TrackedObject(in: context, role: role, text: label,
                                 frame: CGRect(x: x, y: 438, width: 100, height: 24), confidence: 1)
        return Node(handle: handle, item: item, value: value, focused: focus, enabled: enabled, secure: secure)
    }
    var tree = UniversalAppObserver.Discovery()
    tree.bars = [row(kAXMenuBarItemRole, "Project", 32), row(kAXMenuBarItemRole, "Tools", 84)]
    tree.items = [row(kAXMenuItemRole, "Refresh", 100), row(kAXMenuItemRole, "Disabled", 170, enabled: false)]
    let text = row(kAXTextFieldRole, "Name", 750, value: "Draft", focus: true)
    tree.focused = text
    tree.controls = [row(kAXCheckBoxRole, "Pinned", 150, value: "1"), text,
                     row(kAXTextFieldRole, "Private", 310, value: "secret", secure: true)]
    let first = observer.summarize(tree, context: context, words: [], fingerprint: "fixture").snapshot
    guard let id = first.focused?.id, first.elements.first?.id == id, first.element(id)?.center == [500, 500],
          first.focused?.value == "Draft", first.menuBar == ["Project", "Tools"],
          first.openMenuItems == ["Refresh", "Disabled"], first.elements.filter(\.menu).count == 3,
          first.elements.allSatisfy({ $0.label != "Private" && $0.label != "Disabled" }),
          first.elements.first(where: { $0.label == "Pinned" })?.value == "1" else {
        throw AgentError("AX menu discovery, state previews or secure control filtering failed.")
    }
    tree.controls.reverse()
    let reordered = observer.summarize(tree, context: context, words: [], fingerprint: "fixture").snapshot
    guard !reordered.axChanged(from: first), reordered.focused?.id == id else {
        throw AgentError("Observation IDs changed on a reordered AX tree.")
    }
    let updated = row(kAXTextFieldRole, "Name", 750, value: "Updated", focus: true)
    tree.focused = updated
    tree.controls = [updated] + (1...80).map { row(kAXRowRole, "Row \($0)", $0 * 12) }
    let dense = observer.summarize(tree, context: context, words: [], fingerprint: "fixture").snapshot
    guard dense.elements.count == 60, Set(dense.elements.map(\.id)) == Set(1...60),
          dense.element(id)?.value == "Updated", dense.axChanged(from: first) else {
        throw AgentError("Priority ordering, stable IDs or AX change comparison failed.")
    }

    // A batch can enter text only in the field it selected. Return is
    // accepted only after the native search field echoes the requested text.
    func search(_ text: String, modal: Bool = false) -> UniversalAppObserver.Snapshot {
        var view = UniversalAppObserver.Discovery()
        let field = row("AXSearchField", "Lookup", 80, value: text, focus: true)
        view.controls = [field]
        view.focused = field
        view.modal = modal
        return observer.summarize(view, context: context, words: [], fingerprint: "search").snapshot
    }
    let emptySearch = search(""), typedSearch = search("sample")
    guard let searchID = emptySearch.focused?.id,
          PlanningPolicy.canContinue(after: .element(searchID), with: .type("sample"),
                                     before: emptySearch, after: emptySearch),
          PlanningPolicy.canContinue(after: .type("sample"), with: .shortcut("RETURN"),
                                     before: emptySearch, after: typedSearch),
          !PlanningPolicy.canContinue(after: .type("wrong"), with: .shortcut("RETURN"),
                                      before: emptySearch, after: typedSearch),
          !PlanningPolicy.canContinue(after: .type("Updated"), with: .shortcut("RETURN"),
                                      before: first, after: dense),
          !PlanningPolicy.canContinue(after: .element(searchID), with: .type("sample"),
                                      before: emptySearch, after: search("", modal: true)) else {
        throw AgentError("A multi-action turn did not respect focus, search values and modal boundaries.")
    }

    func resumes(_ next: UniversalAppObserver.Snapshot, _ delta: Double? = 0, sameSelection: Bool = true) -> Bool {
        PlanningPolicy.mayResume(before: emptySearch, after: next, sameSelection: sameSelection,
                                  hasTextRange: true, delta: delta)
    }
    guard resumes(emptySearch), !resumes(typedSearch), !resumes(emptySearch, sameSelection: false),
          !resumes(search("", modal: true)), !resumes(emptySearch, nil), !resumes(emptySearch, 0.5) else {
        throw AgentError("Reconciliation failed to preserve a manual edit, modal or selection change.")
    }
    print("Resume checks passed for unchanged targets, changed text, selections, modals and missing pixel evidence.")
    var knobs = UniversalAppObserver.Discovery()
    knobs.controls = [row(kAXSliderRole, "Strength", 600, value: "24.5")]
    let slider = observer.summarize(knobs, context: context, words: [], fingerprint: "slider").snapshot
    guard let knob = slider.elements.first,
          PlanningPolicy.localQuestion("Adjust the strength", in: slider) == .ask(knob.id, "Strength is 24.5. What value?"),
          PlanningPolicy.localQuestion("Adjust strength to 30", in: slider) == nil else {
        throw AgentError("The local question did not bind uniquely to the intended numeric control.")
    }
    let fixture = try textFixture()
    let words = try UniversalAppObserver.ocr(fixture, in: context, controlCount: 7, masking: [], screenRect: { $0 })
    let skipped = try UniversalAppObserver.ocr(fixture, in: context, controlCount: 8, masking: [], screenRect: { $0 })
    let snapshot = observer.summarize(.init(), context: context, words: words, fingerprint: "fixture").snapshot
    guard skipped.isEmpty, words.contains(where: { $0.text.localizedCaseInsensitiveContains("REPORT") }),
          snapshot.ocr.first?.id == 61, snapshot.element(61) == nil else {
        throw AgentError("Sparse-window Vision fallback or OCR namespace check failed.")
    }
    let device = try metalDevice()
    let image = try ObservationImage(device: device)
    let jpeg = try image.jpeg(fixture, bounds: bounds, masks: [])
    guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
          let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
          frame.width == 1280, frame.height == 720 else { throw AgentError("720p observation JPEG failed.") }

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 128,
                                                              height: 72, mipmapped: false)
    descriptor.storageMode = .shared
    guard let a = device.makeTexture(descriptor: descriptor), let b = device.makeTexture(descriptor: descriptor) else {
        throw AgentError("Cannot allocate Metal observation fixture.")
    }
    let region = MTLRegionMake2D(0, 0, 128, 72)
    let black = [UInt32](repeating: 0xFF000000, count: 128 * 72)
    var changed = black
    for i in 0..<(128 * 18) { changed[i] = 0xFFFFFFFF }
    a.replace(region: region, mipmapLevel: 0, withBytes: black, bytesPerRow: 128 * 4)
    b.replace(region: region, mipmapLevel: 0, withBytes: changed, bytesPerRow: 128 * 4)
    let rect = CGRect(x: 0, y: 0, width: 128, height: 72)
    let same = try image.measure(a, bounds: rect, previous: a)
    let diff = try image.measure(b, bounds: rect, previous: a)
    guard same.visualDeltaPct == 0, diff.visualDeltaPct == 25, diff.fingerprint != same.fingerprint else {
        throw AgentError("Metal image delta or fingerprint failed.")
    }
    print("Observer checks passed for menus, AX focus and values, stable IDs, sparse OCR, 720p JPEG and 25% GPU pixel delta.")
}

private func textFixture() throws -> CVPixelBuffer {
    var storage: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, 1600, 900, kCVPixelFormatType_32BGRA, nil, &storage) == kCVReturnSuccess,
          let buffer = storage, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
    else { throw AgentError("Cannot allocate text fixture.") }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 1600, height: 900,
        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw AgentError("Cannot draw the OCR fixture.") }
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
    let string = NSAttributedString(string: "QUARTERLY REPORT", attributes: [
        .font: NSFont.systemFont(ofSize: 72, weight: .medium), .foregroundColor: NSColor.black
    ])
    context.textPosition = CGPoint(x: 200, y: 460)
    CTLineDraw(CTLineCreateWithAttributedString(string), context)
    return buffer
}
