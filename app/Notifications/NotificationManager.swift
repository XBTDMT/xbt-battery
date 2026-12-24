import AppKit
import Foundation
import UserNotifications

/// Sprint 4.4: the THIN UNUserNotificationCenter glue (SPEC sec 0/3/6 — "NotificationManager is the
/// thin UNUserNotificationCenter glue: request, post, category/toggle plumbing"). All judgement
/// lives in the pure decision/derivation layers; this only translates to/from the OS center.
///
/// App-only: `UNUserNotificationCenter.current()` requires a real bundle, so this file is NOT in the
/// BatteryTests target (the seams it conforms to are exercised with mocks). It conforms to both
/// authorization and posting seams so a single live instance serves the enable controller AND the
/// coordinator.
final class LiveNotificationCenter: NotificationAuthorizing, NotificationPresenting, @unchecked Sendable {

    private let center = UNUserNotificationCenter.current()

    func currentStatus() async -> NotificationAuthState {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:                       return .notDetermined
        case .denied:                              return .denied
        case .authorized, .provisional, .ephemeral: return .authorized
        @unknown default:                          return .denied
        }
    }

    /// The ONLY call that may surface the system prompt. SPEC sec 1: options [.alert, .sound] — no
    /// badge (a menu-bar accessory app has no dock badge use here). A throw is treated as denied.
    func requestAuthorization() async -> NotificationAuthState {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            return granted ? .authorized : .denied
        } catch {
            return .denied
        }
    }

    /// Post immediately (nil trigger). The stable per-kind identifier means a newer banner of the
    /// same kind replaces the older entry in Notification Center rather than stacking duplicates.
    @discardableResult
    func post(_ plan: NotificationPlan) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = plan.title
        content.body = plan.body
        content.threadIdentifier = plan.threadIdentifier
        content.sound = plan.playsSound ? .default : nil
        if let symbol = plan.thumbnailSymbol, let thumbnail = await Self.thumbnail(symbol: symbol) {
            content.attachments = [thumbnail]
        }
        let request = UNNotificationRequest(identifier: plan.identifier, content: content, trigger: nil)
        do {
            try await center.add(request)
            return true
        } catch {
            guard !content.attachments.isEmpty else { return false }
        }
        // The thumbnail is decoration: retry without it rather than lose the notice.
        content.attachments = []
        do {
            try await center.add(UNNotificationRequest(identifier: plan.identifier, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }

    /// The symbol as an attachment, or nil if any step fails. A fresh file each post, because the
    /// system moves an attachment's file into its own store.
    private static func thumbnail(symbol: String) async -> UNNotificationAttachment? {
        guard let png = await symbolPNG(symbol) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notification-thumb-\(UUID().uuidString).png")
        do {
            try png.write(to: url)
            return try UNNotificationAttachment(identifier: "thumb", url: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    /// A 64 × 64 pt PNG (2x pixels) of the symbol in `labelColor`, resolved for the app's appearance.
    @MainActor
    private static func symbolPNG(_ name: String) -> Data? {
        let side = 64, scale = 2
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 40, weight: .regular)),
              image.size.width > 0, image.size.height > 0,
              let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side * scale, pixelsHigh: side * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        bitmap.size = NSSize(width: side, height: side)
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSApplication.shared.effectiveAppearance.performAsCurrentDrawingAppearance {
            let canvas = NSRect(x: 0, y: 0, width: side, height: side)
            let fit = min(1, canvas.width / image.size.width, canvas.height / image.size.height)
            let size = NSSize(width: image.size.width * fit, height: image.size.height * fit)
            image.draw(in: NSRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
                                  width: size.width, height: size.height))
            NSColor.labelColor.set()
            canvas.fill(using: .sourceAtop)
        }
        context.flushGraphics()
        return bitmap.representation(using: .png, properties: [:])
    }
}
