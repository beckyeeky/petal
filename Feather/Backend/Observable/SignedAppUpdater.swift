import CoreData
import Foundation
import IDeviceSwift
import NimbleExtensions
import SwiftUI
import UIKit

struct SigningSnapshot: Codable {
	let sourceURL: URL
	let originalBundleID: String
	let payloadBundleID: String
	let sourceVersion: String
	let targetBundleID: String
	let certificateUUID: String
	let options: Options
	let icon: Data?

	private static let filename = "SigningSnapshot.json"

	static func read(for uuid: String) -> Self? {
		let url = FileManager.default.signed(uuid).appendingPathComponent(filename)
		guard let data = try? Data(contentsOf: url) else { return nil }
		return try? JSONDecoder().decode(Self.self, from: data)
	}

	func write(to directory: URL) throws {
		try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.filename), options: .atomic)
	}
}

struct ManualAppUpdate: Identifiable {
	let id: String
	let app: Imported
	let targetBundleID: String
}

@MainActor
final class SignedAppUpdater: ObservableObject {
	static let shared = SignedAppUpdater()

	@Published var confirmation: AppUpdate?
	@Published private(set) var stage: String?
	@Published var result: String?
	@Published var manualSigningApp: ManualAppUpdate?
	private var offeredVersions: [String: String] = [:]

	func offer(_ updates: [AppUpdate]) {
		guard confirmation == nil, stage == nil, result == nil, manualSigningApp == nil else { return }
		confirmation = updates.sorted { $0.appName.localizedStandardCompare($1.appName) == .orderedAscending }.first {
			SigningSnapshot.read(for: $0.localUUID) != nil && offeredVersions[$0.id] != $0.remoteVersion
		}
		if let confirmation {
			offeredVersions[confirmation.id] = confirmation.remoteVersion
		}
	}

	func requestConfirmation(for update: AppUpdate) {
		guard stage == nil, confirmation == nil else { return }
		confirmation = update
	}

	func targetBundleID(for update: AppUpdate) -> String {
		SigningSnapshot.read(for: update.localUUID)?.targetBundleID ??
			(try? fetch(Signed.self, uuid: update.localUUID))?.identifier ?? update.bundleIdentifier
	}

	func prerequisiteIssue(for update: AppUpdate) -> String? {
		guard let snapshot = SigningSnapshot.read(for: update.localUUID) else {
			return .localized("This version has no saved signing options. Download it to sign manually.")
		}
		guard snapshot.targetBundleID != Bundle.main.bundleIdentifier else {
			return .localized("Use another installer to update Petal itself.")
		}
		guard FileManager.default.fileExists(atPath: HeartbeatManager.pairingFile()) else {
			return .localized("Import an IDevice pairing file to install updates automatically.")
		}
		guard certificate(for: snapshot) != nil else {
			return .localized("The original signing certificate is unavailable or expired.")
		}
		let files = snapshot.options.injectionFiles + [snapshot.options.appEntitlementsFile].compactMap { $0 }
		guard files.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }),
			  snapshot.icon.map({ UIImage(data: $0) != nil }) ?? true else {
			return .localized("A saved signing file or custom icon is unavailable.")
		}
		return nil
	}

	func install(_ update: AppUpdate) async {
		guard stage == nil else { return }
		guard prerequisiteIssue(for: update) == nil,
			  let oldApp = try? fetch(Signed.self, uuid: update.localUUID),
			  let snapshot = SigningSnapshot.read(for: update.localUUID),
			  let certificate = certificate(for: snapshot),
			  oldApp.identifier == snapshot.targetBundleID else {
			result = .localized("The original app or signing configuration is unavailable. Choose Sign Manually to continue.")
			return
		}

		stage = .localized("Downloading update…")
		defer { stage = nil }
		let files = FileManager.default
		var newApp: Signed?
		do {
			let (staging, bundle) = try await download(update)
			defer { try? files.removeItem(at: staging) }
			guard Bundle(url: bundle)?.bundleIdentifier == snapshot.payloadBundleID else {
				throw UpdateError.wrongBundle
			}

			stage = .localized("Signing update…")
			var options = snapshot.options
			options.appIdentifier = snapshot.targetBundleID
			let signer = SigningHandler(app: oldApp, options: options, sourceBundle: bundle, provenance: update.sourceProvenance)
			signer.appIcon = snapshot.icon.flatMap { UIImage(data: $0) }
			signer.appCertificate = certificate
			do {
				try await signer.copy()
				try await signer.modify()
			} catch {
				try? await signer.clean()
				throw error
			}
			newApp = try fetch(Signed.self, uuid: signer.signedUUID)
			guard let newApp, newApp.identifier == snapshot.targetBundleID,
				  SigningSnapshot.read(for: signer.signedUUID) != nil else {
				throw UpdateError.wrongBundle
			}
			try Storage.shared.context.save()

			stage = .localized("Installing via IDevice…")
			let status = InstallerStatusViewModel(isIdevice: true)
			let archive = ArchiveHandler(app: newApp, viewModel: status)
			defer { archive.clean() }
			try await archive.move()
			let ipa = try await archive.archive()
			try await InstallationProxy(viewModel: status).install(at: ipa)
		} catch {
			if let newApp { Storage.shared.deleteApp(for: newApp) }
			result = .localized("Update failed. The previous package was kept.") + "\n" + error.localizedDescription
			return
		}

		do {
			try files.removeFileIfNeeded(at: files.signed(update.localUUID))
			Storage.shared.deleteApp(for: oldApp)
			try Storage.shared.context.save()
			UpdateManager.shared.didReplace(update)
			result = .localized("Update installed. The previous package was removed.")
		} catch {
			UpdateManager.shared.didReplace(update)
			result = .localized("Update installed. Cleanup could not be completed.") + "\n" + error.localizedDescription
		}
	}

	func downloadForManualSigning(_ update: AppUpdate) async {
		guard stage == nil else { return }
		stage = .localized("Downloading update…")
		defer { stage = nil }
		do {
			let (staging, bundle) = try await download(update)
			defer { try? FileManager.default.removeItem(at: staging) }
			let uuid = UUID().uuidString
			let destination = FileManager.default.unsigned(uuid)
			try FileManager.default.createDirectoryIfNeeded(at: destination)
			do {
				let appURL = destination.appendingPathComponent(bundle.lastPathComponent)
				try FileManager.default.moveItem(at: bundle, to: appURL)
				let appBundle = Bundle(url: appURL)
				let imported = Storage.shared.addImported(
					uuid: uuid, source: update.sourceURL, appName: appBundle?.name,
					appIdentifier: appBundle?.bundleIdentifier, appVersion: appBundle?.version,
					appIcon: appBundle?.iconFileName
				) { _ in }
				Storage.shared.addSourceMetadata(for: uuid, kind: .imported, provenance: update.sourceProvenance)
				manualSigningApp = ManualAppUpdate(id: uuid, app: imported, targetBundleID: targetBundleID(for: update))
			} catch {
				try? FileManager.default.removeItem(at: destination)
				throw error
			}
		} catch {
			result = error.localizedDescription
		}
	}

	private func certificate(for snapshot: SigningSnapshot) -> CertificatePair? {
		let storage = Storage.shared
		return storage.getAllCertificates().first {
			$0.uuid == snapshot.certificateUUID && !$0.revoked &&
			($0.expiration.map { $0 > Date() } ?? false) &&
			storage.getFile(.certificate, from: $0) != nil && storage.getFile(.provision, from: $0) != nil
		}
	}

	private func fetch<T: NSManagedObject>(_ type: T.Type, uuid: String) throws -> T? {
		let request = NSFetchRequest<T>(entityName: String(describing: type))
		request.predicate = NSPredicate(format: "uuid == %@", uuid)
		request.fetchLimit = 1
		return try Storage.shared.context.fetch(request).first
	}

	private nonisolated func download(_ update: AppUpdate) async throws -> (staging: URL, bundle: URL) {
		let files = FileManager.default
		let (download, response) = try await URLSession.shared.download(from: update.downloadURL)
		defer { try? files.removeItem(at: download) }
		guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
			throw URLError(.badServerResponse)
		}
		let staging = files.temporaryDirectory.appendingPathComponent("PetalUpdate_\(UUID().uuidString)")
		let ipa = staging.appendingPathComponent("Update.ipa")
		try files.createDirectoryIfNeeded(at: staging)
		let importer = AppFileHandler(file: ipa)
		do {
			try files.moveItem(at: download, to: ipa)
			try await importer.copy()
			try files.removeItem(at: ipa)
			try await importer.extract()
			guard let payload = importer.uniqueWorkDirPayload,
				  let bundle = files.getPath(in: payload, for: "app") else {
				throw SigningFileHandlerError.appNotFound
			}
			let stagedBundle = staging.appendingPathComponent(bundle.lastPathComponent)
			try files.moveItem(at: bundle, to: stagedBundle)
			try? await importer.clean()
			return (staging, stagedBundle)
		} catch {
			try? await importer.clean()
			try? files.removeItem(at: staging)
			throw error
		}
	}

	private enum UpdateError: LocalizedError {
		case wrongBundle

		var errorDescription: String? {
			.localized("The update package does not match the original app or its signed Bundle ID.")
		}
	}
}
