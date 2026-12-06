import Foundation
import SwiftUI

@MainActor
final class QuillUpdater: ObservableObject {
	static let shared = QuillUpdater()
	static let repository = try! GitHubRepository("beckyeeky/petal")

	enum Phase: Equatable { case idle, checking, downloading, signing, ready, failed(String) }

	@Published private(set) var latest: GitHubRelease?
	@Published private(set) var phase: Phase = .idle
	@Published var signedUpdate: AnyApp? {
		didSet { if signedUpdate?.id != oldValue?.id { installLabel = nil; installFraction = 0 } }
	}
	@Published var installLabel: String?
	@Published var installFraction: Double = 0
	@Published var promptRelease: GitHubRelease?
	@Published var needsCertificate = false
	@Published var openUpdatesPage = false

	static let receiveBetasKey = "Updates.receiveBetas"
	@Published var receiveBetas: Bool {
		didSet {
			guard receiveBetas != oldValue else { return }
			UserDefaults.standard.set(receiveBetas, forKey: Self.receiveBetasKey)
			Task { await check() }
		}
	}
	private let installedKey = "Updates.installedRelease"
	private let skippedKey = "Updates.skippedRelease"
	private init() {
		let info = Bundle.main.infoDictionary
		let version = (info?["QuillVersionLabel"] as? String) ?? (info?["CFBundleShortVersionString"] as? String) ?? ""
		receiveBetas = UserDefaults.standard.object(forKey: Self.receiveBetasKey) as? Bool
			?? version.localizedCaseInsensitiveContains("beta")
	}

	var currentVersion: String {
		let info = Bundle.main.infoDictionary
		let label = (info?["QuillVersionLabel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
		return label ?? info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
	}

	private var installDate: Date? {
		guard let url = Bundle.main.executableURL else { return nil }
		return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
	}

	static func versionKey(_ text: String) -> [Int]? {
		let parts = text.lowercased().components(separatedBy: " beta")
		let numbers = parts[0].trimmingCharacters(in: .whitespaces).split(separator: ".").compactMap { Int($0) }
		guard !numbers.isEmpty else { return nil }
		let padded = numbers + Array(repeating: 0, count: max(0, 3 - numbers.count))
		guard parts.count > 1 else { return padded + [Int.max] }
		return padded + [Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 1]
	}

	var updateAvailable: Bool {
		guard let latest else { return false }
		if let new = Self.versionKey(Self.displayName(latest)), let current = Self.versionKey(currentVersion) {
			return new.lexicographicallyPrecedes(current) == false && new != current
		}
		if let installed = UserDefaults.standard.object(forKey: installedKey) as? Int64 { return latest.id != installed }
		guard let published = latest.published_at.flatMap(ISO8601DateFormatter().date(from:)), let installDate else { return false }
		return published > installDate
	}

	var releaseNotes: String? {
		guard let body = latest?.body?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty else { return nil }
		// Drop the "## Update x.y" title; the page already shows the version.
		return body
			.components(separatedBy: .newlines)
			.filter { !$0.hasPrefix("## ") && !$0.hasPrefix("# ") }
			.joined(separator: "\n")
			.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	static func displayName(_ release: GitHubRelease) -> String {
		let name = release.name ?? release.tag_name
		return name.hasPrefix("Update ") ? String(name.dropFirst(7)) : name
	}

	var isBusy: Bool { phase == .checking || phase == .downloading || phase == .signing }

	func check() async {
		guard !isBusy else { return }
		phase = .checking
		do {
			let onBeta = receiveBetas
			let releases = try await GitHubReleases.shared.releases(Self.repository).filter { onBeta || !$0.prerelease }
			let newest = releases.sorted { ($0.published_at ?? "") > ($1.published_at ?? "") }.first
			if newest?.id != latest?.id {
				withAnimation(.smooth(duration: 0.4)) { latest = newest }
			} else {
				latest = newest
			}
			phase = .idle
		} catch {
			DevLog.shared.error(error, while: "Checking for Quill updates", category: "Updates")
			phase = .failed(error.localizedDescription)
		}
	}

	func checkOnLaunch() async {
		await check()
		if phase != .idle { phase = .idle; return }
		guard updateAvailable, let latest, UserDefaults.standard.object(forKey: skippedKey) as? Int64 != latest.id else { return }
		promptRelease = latest
	}

	func skip(_ release: GitHubRelease) {
		UserDefaults.standard.set(release.id, forKey: skippedKey)
	}

	func install() {
		guard !isBusy else { return }
		let index = UserDefaults.standard.integer(forKey: "feather.selectedCert")
		guard let certificate = Storage.shared.getCertificate(for: index) else {
			needsCertificate = true
			return
		}
		guard let release = latest else {
			Task {
				await check()
				if latest != nil { install() }
			}
			return
		}
		// Releases ship Petal.ipa; fall back to Quill.ipa or Feather.ipa for compatibility.
		guard let asset = release.matchingAsset(named: "Petal.ipa")
			?? release.matchingAsset(named: "Quill.ipa")
			?? release.matchingAsset(named: "Feather.ipa") else {
			_fail(.localized("This release doesn't include Quill.ipa, so it can't be installed from here."))
			return
		}
		phase = .downloading
		Task {
			var importedCopy: Imported?
			defer { if let importedCopy, importedCopy.managedObjectContext != nil { Storage.shared.deleteApp(for: importedCopy) } }
			do {
				let (temporary, response) = try await GitHubRetry.perform { try await URLSession.shared.download(from: asset.browser_download_url) }
				guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ReleaseError.requestFailed((response as? HTTPURLResponse)?.statusCode ?? 0) }
				let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
				try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
				defer { try? FileManager.default.removeItem(at: folder) }
				let ipa = folder.appendingPathComponent(asset.name)
				try FileManager.default.moveItem(at: temporary, to: ipa)

				let previous = ((try? Storage.shared.context.fetch(Imported.fetchRequest())) ?? []).first { $0.identifier == Bundle.main.bundleIdentifier }
				let imported: Imported = try await withCheckedThrowingContinuation { continuation in
					FR.handlePackageFile(ipa, replacingImport: previous?.uuid ?? "", onImported: { continuation.resume(returning: $0) }) { error in
						if let error { continuation.resume(throwing: error) }
					}
				}
				importedCopy = imported
				phase = .signing
				var options = Options.defaultOptions
				options.appIdentifier = Bundle.main.bundleIdentifier
				options.appName = nil
				options.appVersion = nil
				options.signingOption = .default
				let signed: Signed = try await withCheckedThrowingContinuation { continuation in
					FR.signPackageFile(imported, using: options, icon: nil, certificate: certificate, onSigned: { continuation.resume(returning: $0) }) { error in
						if let error { continuation.resume(throwing: error) }
					}
				}
				for old in (try? Storage.shared.context.fetch(Signed.fetchRequest())) ?? [] where old.identifier == signed.identifier && old.uuid != signed.uuid {
					Storage.shared.deleteApp(for: old)
				}
				UserDefaults.standard.set(release.id, forKey: installedKey)
				phase = .ready
				signedUpdate = AnyApp(base: signed)
			} catch is CancellationError {
				phase = .idle
			} catch {
				DevLog.shared.error(error, while: "Installing Quill update", category: "Updates")
				if case .downloading = phase { UINotificationFeedbackGenerator().notificationOccurred(.error) }
				_fail(error.localizedDescription)
			}
		}
	}

	private func _fail(_ message: String) {
		if case .failed(let previous) = phase, previous == message { phase = .idle }
		Task { @MainActor in self.phase = .failed(message) }
	}
}
