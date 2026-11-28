import GIFKit
import SwiftUI

/// What the Messages extension's controller tells the picker.
@MainActor
@Observable
final class PickerState {
    /// Messages shows the extension either compact (keyboard height) or
    /// expanded (near full screen). The keyboard is only available expanded.
    var isExpanded = false
    /// The GIF currently being downloaded and inserted, if any.
    var sendingID: String?
}

/// The GIF grid shown in the Messages drawer: search, tag filter, and a tap
/// to insert.
struct GIFPickerView: View {
    @Bindable var viewModel: GalleryViewModel
    let picker: PickerState
    let onExpand: () -> Void
    let onPick: (GIFItem) -> Void

    @FocusState private var searchFocused: Bool

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 6)]

    var body: some View {
        if viewModel.isConfigured {
            VStack(spacing: 6) {
                searchField
                TagBar(viewModel: viewModel, maxExpandedHeight: 120)
                if let error = viewModel.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                grid
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
        } else {
            ContentUnavailableView(
                "Not Signed In",
                systemImage: "person.crop.circle.badge.questionmark",
                description: Text("Open GIF Lobster and set your server and API token in Settings.")
            )
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search GIFs", text: $viewModel.searchQuery)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: viewModel.searchQuery) {
            viewModel.debouncedSearch()
        }
        // No keyboard in compact mode: ask Messages for the full sheet first.
        .onChange(of: searchFocused) {
            if searchFocused && !picker.isExpanded { onExpand() }
        }
    }

    @ViewBuilder
    private var grid: some View {
        ScrollView {
            if viewModel.isLoading && viewModel.gifs.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if viewModel.gifs.isEmpty {
                ContentUnavailableView(
                    viewModel.searchQuery.isEmpty ? "No GIFs" : "No Matches",
                    systemImage: "photo.on.rectangle.angled"
                )
            } else {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(viewModel.sortedGIFs) { gif in
                        PickerCell(
                            gif: gif,
                            paused: viewModel.gifsPaused,
                            sending: picker.sendingID == gif.id,
                            loadData: { await viewModel.loadGIFData(for: gif) }
                        )
                        .onTapGesture { onPick(gif) }
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .scrollDismissesKeyboard(.immediately)
    }
}

/// One thumbnail. Loads its own data so a finished download re-renders only
/// this cell (same approach as GIFGridItem).
private struct PickerCell: View {
    let gif: GIFItem
    let paused: Bool
    let sending: Bool
    let loadData: () async -> Data?

    @State private var data: Data?

    var body: some View {
        Group {
            if let data {
                AnimatedGIFView(data: data, paused: paused, contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay { ProgressView() }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 96)
        .clipped()
        .overlay {
            if sending {
                ZStack {
                    Color.black.opacity(0.45)
                    ProgressView().tint(.white)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement()
        .accessibilityLabel(gif.title)
        .accessibilityAddTraits(.isButton)
        .task(id: gif.id) {
            if data == nil { data = await loadData() }
        }
    }
}
