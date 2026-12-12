import SwiftUI
import SwiftData

struct MeetingPreparationView: View {
    let record: MeetingRecord
    let history: MeetingHistoryStore
    let editor: VocabularyEditorStore
    let externalUndoCenter: UndoToastCenter?
    let onTitleSaved: (() -> Void)?
    let onDone: (() -> Void)?
    @State private var title: String
    @State private var error: String?
    @State private var managingVocabulary = false
    @State private var editingDefinition: InsightDefinition?
    @State private var addingDefinition = false
    @State private var showingArchive = false
    @State private var localUndoCenter = UndoToastCenter()
    @State private var setupSources: [MeetingRecord] = []
    @State private var inheritanceNotice: String?

    init(record: MeetingRecord, history: MeetingHistoryStore,
         editor: VocabularyEditorStore,
         undoCenter: UndoToastCenter? = nil,
         onTitleSaved: (() -> Void)? = nil,
         onDone: (() -> Void)? = nil) {
        self.record = record
        self.history = history
        self.editor = editor
        self.externalUndoCenter = undoCenter
        self.onTitleSaved = onTitleSaved
        self.onDone = onDone
        _title = State(initialValue: record.userTitle)
    }

    private var activeUndoCenter: UndoToastCenter { externalUndoCenter ?? localUndoCenter }
    private var showsLocalToastOverlay: Bool { externalUndoCenter == nil }

    private var importer: VocabularyImportController { editor.importer }
    private var availableSetupSources: [MeetingRecord] {
        setupSources.filter { !$0.isDeleted && $0.modelContext === history.context && $0.id != record.id && $0.hasReusableSetup }
    }
    @State private var contextFocusRequest = 0
    @State private var returningToContext = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        Text("Meeting Preparation")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(SameWaveColors.primaryText)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        if record.meetingStatus == .draft {
                            inheritSetupMenu
                        }
                        if let onDone {
                            Button("Done", action: onDone).keyboardShortcut(.defaultAction)
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            Text("Meeting Preparation")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(SameWaveColors.primaryText)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 8)
                            if let onDone {
                                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
                            }
                        }
                        if record.meetingStatus == .draft {
                            HStack {
                                Spacer(minLength: 0)
                                inheritSetupMenu
                            }
                        }
                    }
                }
                Text("Optional. Start whenever you’re ready.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(SameWaveColors.secondaryText)
            }
            .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 16)
            .frame(maxWidth: 640, alignment: .leading)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(SameWaveColors.danger)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let inheritanceNotice {
                            inheritanceStatusBanner(inheritanceNotice)
                        }
                        preparationCard {
                            HStack(spacing: 8) {
                                cardHeaderIcon("textformat", color: SameWaveColors.accent)
                                Text("Meeting title")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SameWaveColors.primaryText)
                                Spacer()
                            }
                            HStack(spacing: 8) {
                                TextField("Meeting title", text: $title).textFieldStyle(.roundedBorder)
                                    .onSubmit(saveTitle)
                                Button("Save", action: saveTitle).disabled(title == record.userTitle)
                            }
                        }
                        preparationCard {
                            MeetingContextView(record: record, history: history, focusRequest: contextFocusRequest)
                        }.id("context")
                        preparationCard {
                            LabeledContent {
                                HStack {
                                    Spacer(minLength: 8)
                                    Button("Manage Vocabulary…") { managingVocabulary = true }.controlSize(.small)
                                        .fixedSize()
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    cardHeaderIcon("character.book.closed", color: SameWaveColors.speakerColor(for: .remote(label: "S2")))
                                    Text("Vocabulary")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(SameWaveColors.primaryText)
                                }
                                Text("\(record.vocabulary.count) saved terms")
                                    .foregroundStyle(SameWaveColors.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if importer.isRunning {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("Extracting vocabulary · \(importer.completedCount)/\(importer.requests.count)")
                                }.font(.caption).foregroundStyle(SameWaveColors.secondaryText)
                            } else if !importer.candidates.isEmpty {
                                Text("\(importer.candidates.count) suggested terms · Open Manage to choose")
                                    .font(.caption).foregroundStyle(SameWaveColors.accent)
                            } else if importer.canRetry {
                                Text("Extraction incomplete · Open Manage to retry")
                                    .font(.caption).foregroundStyle(SameWaveColors.secondaryText)
                            } else if importer.isEnabled, case .failed = importer.state {
                                Text("Extraction failed · Open Manage to try again")
                                    .font(.caption).foregroundStyle(SameWaveColors.danger)
                            }
                            if record.vocabulary.isEmpty {
                                Text("Add terms yourself or extract them from Context.")
                                    .font(.system(size: 12)).foregroundStyle(SameWaveColors.secondaryText)
                            } else {
                                VocabularyPreviewLayout {
                                    ForEach(Array(record.confirmedVocabulary.prefix(12)), id: \.self) { phrase in
                                        Text(phrase).lineLimit(1)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(SameWaveColors.primaryText)
                                            .help(phrase)
                                            .padding(.horizontal, 8).padding(.vertical, 3.5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .fill(SameWaveColors.cardInner)
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                            .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 0.75)
                                                    )
                                            )
                                    }
                                    if record.vocabulary.count > 12 {
                                        Text("+\(record.vocabulary.count - 12)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(SameWaveColors.tertiaryText)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 3.5)
                                    }
                                }
                            }
                        }
                        preparationCard {
                            HStack(spacing: 8) {
                                cardHeaderIcon("sparkles", color: SameWaveColors.speakerColor(for: .remote(label: "S5")))
                                Text("AI Insights")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SameWaveColors.primaryText)
                                Spacer()
                                Button { addingDefinition = true } label: { Label("Add…", systemImage: "plus") }
                                    .controlSize(.small)
                            }
                            ForEach(Array(record.orderedDefinitions.enumerated()), id: \.element.id) { index, definition in
                                Divider().overlay(SameWaveColors.borderSubtle)
                                InsightDefinitionRow(template: definition.template,
                                    canMoveUp: index > 0, canMoveDown: index < record.definitions.count - 1,
                                    moveUp: { moveDefinition(definition.id, to: index - 1) },
                                    moveDown: { moveDefinition(definition.id, to: index + 1) },
                                    edit: { editingDefinition = definition },
                                    remove: { removeDefinitionOptimistically(definition) },
                                    moveToEnd: { dropDefinition($0, before: nil) }) { id in
                                        dropDefinition(id, before: definition.id)
                                }
                            }
                            if record.definitions.isEmpty {
                                Text("Add an insight when you need one.")
                                    .font(.callout).foregroundStyle(SameWaveColors.secondaryText)
                            }
                            if !record.archivedInsightConfigurations.isEmpty {
                                Button("Saved results from removed insights…") { showingArchive = true }
                                    .buttonStyle(.plain).font(.caption).foregroundStyle(SameWaveColors.accent)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .clipped()
                .foregroundStyle(SameWaveColors.primaryText)
                .onChange(of: contextFocusRequest) { _, _ in proxy.scrollTo("context", anchor: .top) }
                .sheet(isPresented: $managingVocabulary, onDismiss: {
                    if returningToContext { contextFocusRequest += 1; returningToContext = false }
                }) {
                    MeetingVocabularyView(record: record, editor: editor, manageContext: {
                        returningToContext = true
                        managingVocabulary = false
                    })
                        .modifier(SettingsSheet())
                }
                .sheet(item: $editingDefinition) { definition in
                    InsightDefinitionEditor(record: record, history: history, definition: definition, undoCenter: activeUndoCenter)
                        .modifier(SettingsSheet())
                }
                .sheet(isPresented: $addingDefinition) {
                    InsightDefinitionEditor(record: record, history: history, definition: nil, undoCenter: activeUndoCenter)
                        .modifier(SettingsSheet())
                }
                .sheet(isPresented: $showingArchive) {
                    ArchivedInsightResults(record: record).modifier(SettingsSheet())
                }
            }
        }
        .background(SameWaveColors.canvas)
        .foregroundStyle(SameWaveColors.primaryText)
        .overlay(alignment: .bottom) {
            if showsLocalToastOverlay {
                UndoToastView(center: localUndoCenter)
                    .padding(.bottom, 16)
            }
        }
        .onAppear {
            do {
                var descriptor = FetchDescriptor<MeetingRecord>(
                    sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
                descriptor.fetchLimit = 24
                setupSources = try history.context.fetch(descriptor).filter { $0.id != record.id && $0.hasReusableSetup }
            } catch { self.error = error.localizedDescription }
        }
        .onDisappear {
            if showsLocalToastOverlay {
                localUndoCenter.commitPending()
            }
        }
    }

    private func removeDefinitionOptimistically(_ definition: InsightDefinition) {
        do {
            let snapshot = try history.removeDefinition(definition, from: record)
            error = nil
            activeUndoCenter.enqueue(
                message: String(localized: "Removed \u{201c}\(snapshot.title)\u{201d}"),
                onUndo: {
                    try history.restoreDefinition(snapshot, into: record)
                }
            )
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func inheritSetup(from source: MeetingRecord) {
        do {
            let result = try history.inheritConfiguration(from: source, into: record)
            inheritanceNotice = String(localized: "Inherited setup from \(source.displayTitle). Documents: \(result.documents) · Terms: \(result.terms) · Insights: \(result.insights).")
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func moveDefinition(_ id: UUID, to index: Int) {
        do { try history.moveDefinition(id: id, to: index, in: record); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func dropDefinition(_ id: UUID, before destination: UUID?) -> Bool {
        let definitions = record.orderedDefinitions
        guard let source = definitions.firstIndex(where: { $0.id == id }), id != destination else { return false }
        let target = destination.flatMap { value in definitions.firstIndex { $0.id == value } } ?? definitions.count
        moveDefinition(id, to: target > source ? target - 1 : target)
        return true
    }

    private var inheritSetupMenu: some View {
        Menu {
            ForEach(availableSetupSources) { source in
                let summary = String(localized: "Documents: \(source.documents.count) · Terms: \(source.vocabulary.count) · Insights: \(source.definitions.count)")
                Button {
                    inheritSetup(from: source)
                } label: {
                    Text(verbatim: "\(source.displayTitle) · \(summary)")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                Text("Inherit Setup…")
                    .font(.system(size: 12, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.tertiaryText)
            }
            .foregroundStyle(availableSetupSources.isEmpty ? SameWaveColors.tertiaryText : SameWaveColors.primaryText)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(SameWaveColors.subtlePillFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 0.75)
                    )
            )
            .accessibilityElement(children: .combine)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Copies documents, vocabulary, and insights. Untouched defaults are replaced; other setup is merged.")
        .fixedSize()
        .disabled(availableSetupSources.isEmpty)
        .accessibilityIdentifier("preparation.inheritSetup")
    }

    private func inheritanceStatusBanner(_ notice: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(SameWaveColors.success)
                .padding(.top, 1)
            Text(notice)
                .font(.system(size: 12))
                .foregroundStyle(SameWaveColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { inheritanceNotice = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SameWaveColors.tertiaryText)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Dismiss"))
            .accessibilityLabel(String(localized: "Dismiss"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(SameWaveColors.success.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(SameWaveColors.success.opacity(0.22), lineWidth: 0.75)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preparation.inheritanceNotice")
    }

    private func cardHeaderIcon(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 22, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(color.opacity(0.13))
            )
    }

    private func preparationCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11, content: content)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(SameWaveColors.cardSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
                    )
            )
    }

    private func saveTitle() {
        do {
            record.userTitle = title.trimmed
            try history.save()
            title = record.userTitle
            error = nil
            onTitleSaved?()
        } catch { self.error = String(localized: "Could not save title: \(error.localizedDescription)") }
    }
}

private struct VocabularyPreviewLayout: Layout {
    private let spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.replacingUnspecifiedDimensions().width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrangement(width: bounds.width, subviews: subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangement(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: width, height: y + rowHeight), frames)
    }
}

struct ArchivedInsightResults: View {
    let record: MeetingRecord
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Saved Insight Results").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(16)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text("These insights were removed from preparation. Their saved versions remain available.")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(record.archivedInsightConfigurations, id: \.id) { configuration in
                        InsightResultCard(meetingID: record.id, configuration: configuration,
                            snapshots: record.insightSnapshots.filter { $0.definitionID == configuration.id })
                    }
                }.padding(20)
            }
        }.frame(width: 500, height: 440)
    }
}
