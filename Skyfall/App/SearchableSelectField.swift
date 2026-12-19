import AppKit
import SwiftUI

/// One option for `SearchableSelectField`.
struct ChoiceItem: Identifiable, Hashable {
    let id: String
    let title: String
    var subtitle: String = ""
    var symbol: String = "circle"
    var badge: String? = nil
}

/// A searchable select control for long lists, such as voices and models. The button shows the
/// chosen item's name; clicking it opens a popover with a search field.
struct SearchableSelectField: View {
    let items: [ChoiceItem]
    let selectedID: String?
    let placeholder: String
    var searchPlaceholder: String = "Search"
    var isLoading: Bool = false
    var isDisabled: Bool = false
    var emptyMessage: String = "Nothing to choose yet"
    var popoverWidth: CGFloat = 330
    let onSelect: (ChoiceItem) -> Void

    @State private var showPopover = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var selected: ChoiceItem? {
        guard let selectedID else { return nil }
        return items.first(where: { $0.id == selectedID })
    }

    private var filtered: [ChoiceItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { item in
            item.title.lowercased().contains(q)
                || item.subtitle.lowercased().contains(q)
                || (item.badge?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(selected?.title ?? placeholder)
                    .font(.system(size: 13))
                    .foregroundStyle(selected == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1)
        .accessibilityLabel(selected?.title ?? placeholder)
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            popoverContent
        }
        .onChange(of: showPopover) { _, isOpen in
            if isOpen {
                query = ""
                DispatchQueue.main.async { searchFocused = true }
            }
        }
    }

    private var popoverContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(searchPlaceholder, text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))
            .padding(10)

            Divider()

            if isLoading && items.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 116)
            } else if filtered.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text(query.isEmpty ? emptyMessage : "No matches for “\(query)”")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(18)
                .frame(maxWidth: .infinity, minHeight: 116)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filtered) { item in
                            ChoiceRow(item: item, isSelected: item.id == selectedID) {
                                onSelect(item)
                                showPopover = false
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(height: min(324, CGFloat(filtered.count) * 46 + 12))
                .scrollIndicators(.automatic)
            }

            if isLoading && !items.isEmpty {
                Divider()
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                    Text("Refreshing…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
            }
        }
        .frame(width: popoverWidth)
    }
}

private struct ChoiceRow: View {
    let item: ChoiceItem
    let isSelected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 9) {
                Image(systemName: item.symbol)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let badge = item.badge, !badge.isEmpty {
                            Text(badge.uppercased())
                                .font(.system(size: 8.5, weight: .bold))
                                .tracking(0.5)
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                        }
                    }
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 6)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 44, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background {
                if isSelected || hovered {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovered ? 0.08 : 0.05))
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
