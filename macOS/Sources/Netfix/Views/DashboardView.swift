import SwiftUI

struct DashboardView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var connectivity: ConnectivityMonitor

    private let columns = [GridItem(.adaptive(minimum: 230), spacing: 14)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if !state.reports.isEmpty && !state.isRunning {
                    verdict
                }
                section(title: "This Mac and your local network",
                        subtitle: "Layers 1–4. Netfix never contacts servers on the internet.",
                        layers: OSILayer.allCases)
            }
            .padding(24)
        }
        .navigationTitle(Screen.dashboard.rawValue)
        .toolbar { runButtons }
        .inspector(isPresented: Binding(get: { state.selectedLayer != nil },
                                      set: { if !$0 { state.selectedLayer = nil } })) {
            if let selected = state.selectedLayer {
                LayerDetailView(layer: selected)
                    .inspectorColumnWidth(min: 280, ideal: 340)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Network health").font(.largeTitle.bold())
                Text("Troubleshoot bottom-up: fix the lowest failing layer first.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    @ToolbarContentBuilder
    private var runButtons: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                state.runInBackground(OSILayer.allCases)
            } label: {
                Label("Run All Layers (1–4)", systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.isRunning)
        }
    }

    private var verdict: some View {
        let text = Diagnosis.summarize(Array(state.reports.values))
        let worst = state.reports.values.map(\.status).max() ?? .pass
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: worst.symbol).font(.title2).foregroundStyle(worst.color)
            Text(markdown: text).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(worst.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func section(title: String, subtitle: String, layers: [OSILayer]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(layers) { layer in
                    LayerCard(layer: layer, isSelected: state.selectedLayer == layer) { state.selectedLayer = layer }
                }
            }
        }
    }
}

struct LayerCard: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var prefs: Preferences
    @EnvironmentObject private var connectivity: ConnectivityMonitor
    let layer: OSILayer
    let isSelected: Bool
    let onSelect: () -> Void

    private var report: LayerReport? { state.reports[layer] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: layer.symbol)
                    .font(.title2)
                    .foregroundStyle(prefs.accent.color)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Layer \(layer.rawValue)").font(.caption).foregroundStyle(.secondary)
                    Text(layer.name).font(.headline)
                }
                Spacer()
                StatusIcon(status: report?.status, running: state.running.contains(layer))
                    .font(.title3)
            }

            Text(report?.summary ?? layer.blurb)
                .font(.callout)
                .foregroundStyle(report == nil ? .secondary : .primary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .topLeading)

            HStack {
                if let report {
                    Text(report.date, style: .time).font(.caption).foregroundStyle(.tertiary)
                }
                Spacer()
                Button("Details", action: onSelect).buttonStyle(.link).disabled(report == nil)
                Button("Run") { state.runInBackground([layer]) }
                    .disabled(state.isRunning)
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isSelected ? prefs.accent.color : (report?.status.color.opacity(0.35) ?? .clear),
                              lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { if report != nil { onSelect() } }
    }
}

struct LayerDetailView: View {
    @EnvironmentObject private var state: AppState
    let layer: OSILayer

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(layer.title, systemImage: layer.symbol).font(.title2.bold())
                Text(layer.explanation).font(.callout).foregroundStyle(.secondary)
                Label("Works offline", systemImage: "house")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)

                Divider()

                if let report = state.reports[layer] {
                    FindingsList(report: report)
                } else {
                    Text("Not run yet.").foregroundStyle(.secondary)
                }

                Button {
                    state.runInBackground([layer])
                } label: {
                    Label("Run again", systemImage: "arrow.clockwise")
                }
                .disabled(state.isRunning)
            }
            .padding()
        }
    }
}

struct FindingsList: View {
    let report: LayerReport

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(report.findings) { finding in
                HStack(alignment: .top, spacing: 8) {
                    StatusIcon(status: finding.status)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(finding.title).font(.subheadline.weight(.semibold))
                        Text(finding.detail).font(.callout).textSelection(.enabled)
                        if let advice = finding.advice, finding.status >= .warning {
                            Label(advice, systemImage: "wrench.and.screwdriver")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                        }
                    }
                }
            }
        }
    }
}

extension Text {
    /// Renders inline Markdown (bold, italics) while keeping line breaks.
    init(markdown: String) {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        self.init((try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown))
    }
}
