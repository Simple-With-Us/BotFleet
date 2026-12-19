// Native macOS Avatar Studio sheet for previewing avatar families, live
// situation states, color skins, and validating/uploading one-file WebP packs.

import SwiftUI
import UniformTypeIdentifiers
import CompanionCore

struct MacAvatarStudioSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss

    let target: MacBotEditorTarget
    @Binding var selectedCrop: AvatarCrop
    @Binding var selectedRecolorable: AvatarRecolorable
    var onUploaded: ((Bot) -> Void)? = nil

    @State private var previewColor: String
    @State private var previewExpression: MacMascotExpression = .idle
    @State private var importedFileName: String?
    @State private var importedData: Data?
    @State private var report: AvatarValidationReport?
    @State private var isImporterPresented = false
    @State private var isUploading = false
    @State private var errorMessage: String?

    private static let previewSituations: [MacMascotExpression] = [
        .idle, .thinking, .working, .speaking, .tools, .computer, .memory, .alerting,
    ]

    private static let swatchOrder: [String] = [
        "orange", "blue", "green", "purple", "pink", "red",
        "cyan", "yellow", "teal", "coral", "white", "black",
    ]

    private static let maxImportBytes = 10 * 1024 * 1024

    init(
        target: MacBotEditorTarget,
        selectedCrop: Binding<AvatarCrop>,
        selectedRecolorable: Binding<AvatarRecolorable>,
        onUploaded: ((Bot) -> Void)? = nil
    ) {
        self.target = target
        self._selectedCrop = selectedCrop
        self._selectedRecolorable = selectedRecolorable
        self.onUploaded = onUploaded
        _previewColor = State(initialValue: target.bot?.color ?? "orange")
    }

    private var canUpload: Bool {
        !target.isNative && session.canUploadAvatar
    }

    private var companionBase: URL? {
        TVFaceOneFilePacks.companionBase(host: session.host, port: session.port)
    }

    private var previewTint: Color {
        MacAvatarColor.color(for: previewColor) ?? .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Avatar Studio")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Preview built-in families, test situation expressions, and validate one-file animated WebP packs.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            HStack(alignment: .top, spacing: 18) {
                previewColumn
                    .frame(width: 220)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        familySection
                        colorPreviewSection
                        packImportSection
                        if let activeReport = report {
                            checklistSection(activeReport)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(height: 430)

            if let message = errorMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if !canUpload {
                    Label(
                        "Connect to a paired server to upload custom one-file packs.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if isUploading {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Uploading Avatar Pack")
                }
                if importedData != nil {
                    Button("Upload & Apply Pack", action: uploadImportedPack)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canUpload || isUploading || !(report?.ok ?? false))
                }
            }
        }
        .padding(20)
        .frame(width: 680)
        .interactiveDismissDisabled(isUploading)
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: [.webP],
            allowsMultipleSelection: false,
            onCompletion: handleImport
        )
    }

    private var previewColumn: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
                    )
                if let packData = importedData, report?.manifest != nil {
                    AnimatedWebPAvatar(
                        data: packData,
                        state: previewExpression.rawValue,
                        size: 128,
                        animated: true,
                        recolorColor: previewColor,
                        recolorable: selectedRecolorable
                    )
                } else if selectedCrop == .tvface {
                    MacTVFaceAvatar(
                        color: previewColor,
                        state: previewExpression.rawValue,
                        size: 128,
                        animated: true,
                        fallbackSymbol: previewExpression.symbolName,
                        companionBase: companionBase
                    )
                } else {
                    Image(systemName: previewExpression.symbolName)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 68, height: 68)
                        .foregroundStyle(previewTint)
                        .padding(22)
                        .background(previewTint.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
            }
            .frame(width: 176, height: 176)

            Text(previewExpression.displayLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(Self.previewSituations, id: \.self) { situation in
                    Button(situation.rawValue.capitalized) {
                        previewExpression = situation
                    }
                    .buttonStyle(.bordered)
                    .tint(previewExpression == situation ? .accentColor : .secondary)
                    .controlSize(.small)
                }
            }
        }
    }

    private var familySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Built-In Families")
                .font(.headline)
            ForEach(AvatarFamilyRegistry.families) { family in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(family.displayName)
                                .font(.subheadline.weight(.semibold))
                            if selectedCrop == family.crop && importedData == nil {
                                Text("Selected")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.16))
                                    .clipShape(Capsule())
                            }
                        }
                        Text(family.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(family.skins.count) skins · \(family.multiGifOnlyStates.isEmpty ? "all states vector" : "still fallback for \(family.multiGifOnlyStates.joined(separator: ", "))")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(selectedCrop == family.crop && importedData == nil ? "Active" : "Use") {
                        importedData = nil
                        importedFileName = nil
                        report = nil
                        selectedCrop = family.crop
                        selectedRecolorable = family.defaultRecolorable
                    }
                    .controlSize(.small)
                    .disabled(selectedCrop == family.crop && importedData == nil)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var colorPreviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Live Color Preview")
                .font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 26), spacing: 8)], spacing: 8) {
                ForEach(Self.swatchOrder, id: \.self) { name in
                    let fill = MacAvatarColor.color(for: name) ?? .accentColor
                    Button {
                        previewColor = name
                    } label: {
                        Circle()
                            .fill(fill)
                            .frame(width: 24, height: 24)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        previewColor == name ? Color.primary : Color.secondary.opacity(0.35),
                                        lineWidth: previewColor == name ? 2.5 : 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(name.capitalized)
                    .accessibilityLabel("Preview \(name) color")
                }
            }
            Text("Swatches preview skins and recolorable WebP packs live.\u{00A0} Hosted profile saves update the crop, recoloring mode, and uploaded pack.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var packImportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("One-File WebP Pack")
                .font(.headline)
            HStack(spacing: 10) {
                Button("Choose .webp Pack…", systemImage: "doc.badge.plus") {
                    errorMessage = nil
                    isImporterPresented = true
                }
                .disabled(isUploading)
                if let fileName = importedFileName {
                    Text(fileName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Clear") {
                        importedData = nil
                        importedFileName = nil
                        report = nil
                    }
                    .controlSize(.small)
                }
            }
            if selectedCrop == .animated || importedData != nil {
                Picker("Color Recoloring", selection: $selectedRecolorable) {
                    Text("None").tag(AvatarRecolorable.none)
                    Text("Shell").tag(AvatarRecolorable.shell)
                    Text("Full").tag(AvatarRecolorable.full)
                }
                .pickerStyle(.segmented)
                Text("Shell tints the outer bezel while preserving bright visor glyphs.\u{00A0} Full tints all opaque pixels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func checklistSection(_ report: AvatarValidationReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Pack Checklist")
                    .font(.headline)
                Spacer()
                Text(report.ok ? "Passed" : "Needs Fixes")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(report.ok ? Color.green : Color.red)
            }
            Text("\(AvatarPackValidator.formatBytes(report.byteCount)) of 2.00 MiB · Core states covered: \(report.coveredCoreStates.count)/\(AvatarPackValidator.coreAvatarStates.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(report.checks) { row in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: iconName(for: row.status))
                            .foregroundStyle(iconColor(for: row.status))
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.label)
                                .font(.caption.weight(.medium))
                            Text(row.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func iconName(for status: AvatarCheckStatus) -> String {
        switch status {
        case .pass: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.circle.fill"
        }
    }

    private func iconColor(for status: AvatarCheckStatus) -> Color {
        switch status {
        case .pass: return .green
        case .warn: return .orange
        case .fail: return .red
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let didStart = url.startAccessingSecurityScopedResource()
            defer {
                if didStart { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                guard data.count <= Self.maxImportBytes else {
                    errorMessage = "Choose a WebP file of 10 MB or smaller."
                    return
                }
                let validation = AvatarPackValidator.validate(data: data, fileName: url.lastPathComponent)
                importedData = data
                importedFileName = url.lastPathComponent
                report = validation
                if validation.manifest != nil {
                    selectedRecolorable = .shell
                }
                errorMessage = nil
            } catch {
                errorMessage = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    private func uploadImportedPack() {
        guard canUpload, let data = importedData, report?.ok == true else { return }
        isUploading = true
        errorMessage = nil
        Task { @MainActor in
            defer { isUploading = false }
            do {
                let updated = try await session.uploadAvatarPack(
                    data,
                    mime: "image/webp",
                    crop: .animated,
                    recolorable: selectedRecolorable,
                    target: target
                )
                selectedCrop = updated.avatarCrop ?? .animated
                selectedRecolorable = updated.recolorable ?? selectedRecolorable
                onUploaded?(updated)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
