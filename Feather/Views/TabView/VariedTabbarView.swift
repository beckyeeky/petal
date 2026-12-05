//
//  VariedTabbarView.swift
//  Feather
//
//  Created by samara on 11.04.2025.
//

import SwiftUI
import NimbleExtensions

struct VariedTabbarView: View {
	@StateObject private var updater = SignedAppUpdater.shared

	init() {}
	
	var body: some View {
		Group {
			if #available(iOS 18, *) {
				ExtendedTabbarView()
			} else {
				TabbarView()
			}
		}
		.disabled(updater.stage != nil)
		.overlay {
			if let stage = updater.stage {
				ZStack {
					Color.black.opacity(0.2).ignoresSafeArea()
					ProgressView(stage)
						.padding(24)
						.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
				}
			}
		}
		.alert(.localized("Update Available"), isPresented: Binding(
			get: { updater.confirmation != nil },
			set: { if !$0 { updater.confirmation = nil } }
		), presenting: updater.confirmation) { update in
			if updater.prerequisiteIssue(for: update) == nil {
				Button(.localized("Install Update")) {
					Task { await updater.install(update) }
				}
			}
			Button(.localized("Sign Manually")) {
				Task { await updater.downloadForManualSigning(update) }
			}
			Button(.localized("Cancel"), role: .cancel) {}
		} message: { update in
			let target = updater.targetBundleID(for: update)
			let versions = "\(update.localVersion ?? "–") → \(update.remoteVersion)"
			let detail = updater.prerequisiteIssue(for: update) ??
				.localized("Petal will reuse the saved signing settings and remove the previous package after IDevice confirms installation.")
			Text(verbatim: "\(update.appName)\n\(versions)\n\(target)\n\n\(detail)")
		}
		.alert(.localized("Update"), isPresented: Binding(
			get: { updater.result != nil },
			set: { if !$0 { updater.result = nil } }
		), presenting: updater.result) { _ in
			Button(.localized("OK"), role: .cancel) {}
		} message: { message in
			Text(verbatim: message)
		}
		.fullScreenCover(item: $updater.manualSigningApp) { update in
			SigningView(app: update.app, updateBundleID: update.targetBundleID)
		}
	}
}
