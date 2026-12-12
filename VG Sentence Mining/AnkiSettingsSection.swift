import MiningCore
import SwiftUI

struct AnkiSettingsSection: View {
    @ObservedObject var model: AppModel
    @State private var language: GameLanguage = .german
    @State private var showingMapping = true

    private var target: Binding<AnkiNoteConfiguration> {
        Binding(get: { model.ankiTargets[language] ?? AnkiNoteConfiguration(profileName: "", deckName: "", noteTypeName: "", mapping: [:]) },
                set: { model.updateAnkiConfiguration($0, for: language) })
    }

    private var exportRoles: [AnkiFieldRole] { AnkiFieldRole.allCases.filter { !$0.isAutomatic } }

    private var sharedFields: [(field: String, roles: [AnkiFieldRole])] {
        let mapping = target.wrappedValue.mapping
        var seen = Set<String>()
        return exportRoles.compactMap { role in
            guard let field = mapping[role], !field.isEmpty, seen.insert(field).inserted else { return nil }
            let roles = exportRoles.filter { mapping[$0] == field }
            return roles.count > 1 ? (field, roles) : nil
        }
    }

    var body: some View {
        Group {
            Section("Connection") { connectionControls }
            if let catalog = model.ankiCatalog, let profile = catalog.profileName {
                Section {
                    LabeledContent("Profile", value: profile)
                    selectionRow("Configure for", value: language.name, selection: $language,
                                 options: model.enabledLanguages, titleFor: { $0.name })
                    fieldPicker("Deck", selection: target.deckName, options: catalog.decks, placeholder: "Choose a deck…")
                    fieldPicker("Note type", selection: target.noteTypeName, options: catalog.noteTypes, placeholder: "Choose a note type…")
                } header: {
                    Text("Export destination")
                } footer: {
                    Text("Click Save to keep these choices for this language and Anki profile. The note type controls the card layout.")
                }
                .disabled(model.refreshingAnki)

                if model.loadingAnkiFields.contains(language) {
                    Section { HStack { ProgressView().controlSize(.small); Text("Reading note fields…") } }
                } else if let fields = model.ankiFields[target.wrappedValue.noteTypeName] {
                    mappingSection(fields: fields)
                        .disabled(model.refreshingAnki)
                }
                Section {
                    Button("Save export settings") { model.saveAnkiSettings(for: language) }
                        .disabled(model.refreshingAnki || model.loadingAnkiFields.contains(language))
                    if model.savedAnkiLanguage == language { Text("Settings saved.").foregroundStyle(.secondary) }
                    if let error = model.ankiConfigurationErrors[language] { errorLabel(error) }
                }
            }
        }
        .task { language = model.language; model.refreshAnki() }
        .onChange(of: model.enabledLanguages) {
            if !model.enabledLanguages.contains(language) { language = model.language }
        }
    }

    @ViewBuilder private var connectionControls: some View {
        LabeledContent("Card app") {
            if model.refreshingAnki {
                ProgressView().controlSize(.small).accessibilityLabel("Connecting")
            } else {
                Text(model.ankiCatalog?.appName ?? "Disconnected")
                    .foregroundStyle(.secondary)
            }
        }
        if model.ankiCatalog?.isMeguri == true {
            Text("Cards use the deck and note type selected in Meguri → Settings → Integrations. Meguri maps card text, audio, and screenshots to that note type.")
                .foregroundStyle(.secondary)
        } else if model.ankiCatalog == nil && model.ankiError == nil {
            Text("In Meguri, turn on AnkiConnect in Settings → Integrations. In Anki, enable the AnkiConnect add-on.")
                .foregroundStyle(.secondary)
        }
        if let error = model.ankiError, model.ankiCatalog?.profileName == nil {
            errorLabel(error)
        }
        Button(model.ankiCatalog == nil ? "Connect" : "Refresh connection", action: model.refreshAnki)
            .disabled(model.refreshingAnki)
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func mappingSection(fields: [String]) -> some View {
        Section {
            DisclosureGroup("Field mapping", isExpanded: $showingMapping) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Choose the Anki field for each item. Choose “Do not export” to leave out an optional item.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !sharedFields.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Combined fields", systemImage: "text.badge.plus").font(.callout.weight(.medium))
                            ForEach(sharedFields, id: \.field) { group in
                                Text("\(group.field): \(group.roles.map(\.title).joined(separator: " + "))")
                            }
                            Text("Text in a shared field appears on separate lines, in the order above.")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                    }
                    ForEach(exportRoles, id: \.self) { role in
                        fieldPicker(role.title, selection: fieldBinding(role), options: fields,
                                    placeholder: role.required ? "Choose a field…" : "Do not export")
                    }
                    HStack {
                        Spacer()
                        Button("Use suggested mapping") { model.suggestAnkiMapping(for: language) }
                    }
                }
            }
        }
    }

    private func fieldPicker(_ title: String, selection: Binding<String>, options: [String], placeholder: String) -> some View {
        let current = selection.wrappedValue
        let missing = !current.isEmpty && !options.contains(current)
        let value = current.isEmpty ? placeholder : missing ? "Missing: \(current)" : current
        return selectionRow(title, value: value, selection: selection,
                            options: [""] + options + (missing ? [current] : []),
                            titleFor: { $0.isEmpty ? placeholder : missing && $0 == current ? "Missing: \($0)" : $0 })
    }

    private func selectionRow<Value: Hashable>(_ title: String, value: String, selection: Binding<Value>, options: [Value], titleFor: @escaping (Value) -> String) -> some View {
        Picker(title, selection: selection) {
            ForEach(options, id: \.self) { item in
                Text(titleFor(item)).tag(item)
            }
        }
        .help(value)
    }

    private func fieldBinding(_ role: AnkiFieldRole) -> Binding<String> {
        Binding(get: { target.wrappedValue.mapping[role] ?? "" }, set: { value in
            var configuration = target.wrappedValue
            if value.isEmpty { configuration.mapping.removeValue(forKey: role) }
            else { configuration.mapping[role] = value }
            target.wrappedValue = configuration
        })
    }
}
