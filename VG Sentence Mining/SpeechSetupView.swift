import AppKit
import MiningCore
import MiningSpeech
import SwiftUI

struct SpeechModelLibrary: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            if let progress = model.installationProgress {
                installationProgress(progress)
            } else if model.loadingModels {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Preparing \(model.transcriptionModel.name)…")
                }
            }
            if let error = model.installationError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Show Installation Log") {
                    NSWorkspace.shared.open(model.speechDirectories.runtimeDirectory.appendingPathComponent("Logs/installation.log"))
                }
            } else if let error = model.modelLoadError, model.installingModel == nil {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            ForEach(TranscriptionModel.allCases, id: \.self) { choice in
                modelRow(choice)
            }
        } header: {
            Text("Transcription")
        } footer: {
            if model.recording || model.starting || model.stopping || model.choosingWindow {
                Text("Stop capture before changing speech models or their location.")
            } else {
                Text("Models run locally after installation. The first load also downloads shared speech detection files.")
            }
        }
        .onAppear { model.refreshInstalledModels() }

        Section("Storage") {
            LabeledContent("Speech folder") {
                Text((model.speechDirectories.directory.path as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(model.speechDirectories.directory.path)
            }
            HStack {
                Button("Change…", action: model.chooseSpeechFolder)
                if model.speechDirectories.directory != SpeechDirectories.defaultDirectory {
                    Button("Use Default", action: model.useDefaultSpeechFolder)
                }
            }
            .disabled(!model.canChangeTranscriptionModel)
        }
    }

    private func installationProgress(_ progress: SpeechInstallProgress) -> some View {
        let cancelling = progress.message == "Cancelling installation…"
        return LabeledContent {
            Button("Cancel", action: model.cancelInstallation).disabled(cancelling)
        } label: {
            if let fraction = progress.fraction {
                ProgressView(value: fraction) { Text(progress.message) }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(progress.message)
                }
            }
        }
    }

    private func modelRow(_ choice: TranscriptionModel) -> some View {
        let installed = model.installedModels.contains(choice)
        let selected = model.transcriptionModel == choice
        let compatible = choice.supports(model.language)
        return LabeledContent {
            if !compatible {
                Text("Unavailable for \(model.language.name)").foregroundStyle(.secondary)
            } else if selected && model.modelsReady {
                Label("Active", systemImage: "checkmark")
                    .foregroundStyle(.secondary)
            } else if model.installingModel != choice {
                if installed && selected && model.modelLoadError != nil {
                    Button("Run Installer Again") { model.installModel(choice) }
                        .disabled(!model.canChangeTranscriptionModel)
                        .accessibilityLabel("Run the installer for \(choice.name) again")
                        .help("Check the installed model files and download any missing files.")
                }
                Button(installed ? (selected ? "Load" : "Use Model") : "Install") {
                    if installed {
                        if selected { model.loadModels() } else { model.setTranscriptionModel(choice) }
                    } else { model.installModel(choice) }
                }
                .disabled(!model.canChangeTranscriptionModel)
                .accessibilityLabel("\(installed ? "Load" : "Install") \(choice.name)")
            }
        } label: {
            Text(choice.name)
            Text(choice.downloadDetail + "\n" + choice.detail)
        }
    }
}
