import SwiftData
import SwiftUI

// MARK: - Category

/// Creates or edits one category. The writes and their rules are those of
/// `TaxonomyEditor`, as on the Mac. A failed write keeps the sheet open with
/// the entries.
struct CategoryEditScreen: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Environment(\.dismiss)
  private var dismiss
  @Query(sort: \Category.sortOrder)
  private var allCategories: [Category]

  let category: Category?
  let folders: [Folder]

  @State
  private var name: String
  @State
  private var description: String
  @State
  private var folderLabel: String?
  /// The fields at the open of the screen. Save writes only what differs.
  @State
  private var loadedFields: TaxonomyEditor.CategoryFields
  @State
  private var articleCount = 0
  @State
  private var isReassignPresented = false
  /// Opens on the system fallback, so the resting choice is the safe move.
  @State
  private var reassignTarget = uncategorizedLabel
  /// A running write disables every submit button, so a second tap cannot
  /// submit twice.
  @State
  private var operation: TaxonomyOperation

  init(category: Category?, folders: [Folder], operation: TaxonomyOperation = TaxonomyOperation()) {
    self.category = category
    self.folders = folders
    _name = State(initialValue: category?.displayName ?? "")
    _description = State(initialValue: category?.categoryDescription ?? "")
    _folderLabel = State(initialValue: category?.folderLabel)
    _loadedFields = State(
      initialValue: TaxonomyEditor.CategoryFields(
        name: category?.displayName ?? "", description: category?.categoryDescription ?? "",
        folderLabel: category?.folderLabel))
    _operation = State(initialValue: operation)
  }

  private var isNew: Bool { category == nil }
  private var isSystem: Bool { category?.isSystem ?? false }

  var body: some View {
    NavigationStack {
      Form {
        Section("Name") {
          TextField("Category name", text: $name)
            .disabled(isSystem)
        }
        Section("Folder") {
          Picker("Folder", selection: $folderLabel) {
            Text("No Folder").tag(String?.none)
            ForEach(folders) { folder in
              Text(folder.displayName).tag(Optional(folder.label))
            }
          }
          .disabled(isSystem)
        }
        Section("Description") {
          TextField("What belongs in this category", text: $description, axis: .vertical)
            .lineLimit(3...10)
        }
        if !isNew && !isSystem {
          Section {
            Button("Delete Category", role: .destructive, action: beginDelete)
              .disabled(operation.isRunning)
          }
        }
      }
      .navigationTitle(isNew ? "New Category" : "Edit Category")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          if operation.isRunning {
            ProgressView()
              .accessibilityLabel("Saving")
          } else {
            Button(isNew ? "Create" : "Save", action: save)
              .disabled(!TaxonomyEditor.isValidName(name) || !TaxonomyEditor.isValidDescription(description))
          }
        }
      }
    }
    .interactiveDismissDisabled(operation.isRunning)
    .sheet(isPresented: $isReassignPresented) {
      CategoryReassignScreen(
        sourceDisplayName: category?.displayName ?? "", articleCount: articleCount,
        targets: category.map { TaxonomyEditor.reassignTargets(removing: $0.label, from: allCategories) } ?? [],
        selectedTarget: $reassignTarget, isReassigning: operation.isRunning,
        onCancel: { isReassignPresented = false },
        onConfirm: { reassignAndDelete(targetLabel: reassignTarget) })
    }
    .onDisappear { operation.cancel() }
    .taxonomyFailureAlert(operation)
  }

  // MARK: - Writes

  private func save() {
    guard let writer = syncEngine.writer else { return }
    let editor = TaxonomyEditor(writer: writer, operation: operation)
    let sortOrder = TaxonomyEditor.appendedSortOrder(inFolder: folderLabel, among: allCategories)
    if let category {
      editor.updateCategory(
        label: category.label,
        fields: TaxonomyEditor.CategoryFields(name: name, description: description, folderLabel: folderLabel),
        loaded: loadedFields, sortOrder: sortOrder, restarting: classificationEngine, onSuccess: { dismiss() })
    } else {
      editor.createCategory(
        name: name, description: description, folderLabel: folderLabel, sortOrder: sortOrder,
        restarting: classificationEngine, onSuccess: { dismiss() })
    }
  }

  private func beginDelete() {
    guard let writer = syncEngine.writer, let category else { return }
    TaxonomyEditor(writer: writer, operation: operation).beginCategoryRemoval(
      label: category.label, restarting: classificationEngine,
      onRemoved: { dismiss() },
      onArticlesFound: { count in
        articleCount = count
        reassignTarget = uncategorizedLabel
        isReassignPresented = true
      })
  }

  /// The reassign sheet closes before a failure alert shows on this sheet.
  private func reassignAndDelete(targetLabel: String) {
    guard let writer = syncEngine.writer, let category else { return }
    TaxonomyEditor(writer: writer, operation: operation).removeCategory(
      label: category.label, movingArticlesTo: targetLabel, restarting: classificationEngine,
      onFailure: { isReassignPresented = false },
      onSuccess: {
        isReassignPresented = false
        dismiss()
      })
  }
}

/// The confirmation for the removal of a category that holds articles. The
/// user picks the category that takes the articles. A sheet with a picker,
/// not a dialog: Feeder limits a confirmation dialog to three buttons, and the
/// taxonomy can hold more targets.
struct CategoryReassignScreen: View {
  let sourceDisplayName: String
  let articleCount: Int
  let targets: [Category]
  @Binding
  var selectedTarget: String
  let isReassigning: Bool
  let onCancel: () -> Void
  let onConfirm: () -> Void

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(TaxonomyEditor.reassignMessage(sourceDisplayName: sourceDisplayName, articleCount: articleCount))
        }
        Section {
          Picker("Move articles to", selection: $selectedTarget) {
            ForEach(targets, id: \.label) { target in
              Text(target.displayName).tag(target.label)
            }
          }
          .pickerStyle(.navigationLink)
        }
      }
      .navigationTitle("Remove \u{201C}\(sourceDisplayName)\u{201D}?")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel, action: onCancel)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Remove", role: .destructive, action: onConfirm)
            .disabled(isReassigning)
        }
      }
    }
    .interactiveDismissDisabled(isReassigning)
  }
}

// MARK: - Folder

/// Creates, renames, or deletes one folder. A deleted folder moves its
/// categories to the root.
struct FolderEditScreen: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.dismiss)
  private var dismiss
  @Query(sort: \Folder.sortOrder)
  private var allFolders: [Folder]

  let folder: Folder?

  @State
  private var name: String
  /// The name at the open of the screen. Save with this name writes nothing.
  @State
  private var loadedName: String
  @State
  private var isDeleteConfirmationPresented = false
  @State
  private var operation: TaxonomyOperation

  init(folder: Folder?, operation: TaxonomyOperation = TaxonomyOperation()) {
    self.folder = folder
    _name = State(initialValue: folder?.displayName ?? "")
    _loadedName = State(initialValue: folder?.displayName ?? "")
    _operation = State(initialValue: operation)
  }

  private var isNew: Bool { folder == nil }

  var body: some View {
    NavigationStack {
      Form {
        Section("Name") {
          TextField("Folder name", text: $name)
        }
        if !isNew {
          Section {
            Button("Delete Folder", role: .destructive) { isDeleteConfirmationPresented = true }
              .disabled(operation.isRunning)
          }
        }
      }
      .navigationTitle(isNew ? "New Folder" : "Edit Folder")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          if operation.isRunning {
            ProgressView()
              .accessibilityLabel("Saving")
          } else {
            Button(isNew ? "Create" : "Save", action: save)
              .disabled(!TaxonomyEditor.isValidName(name))
          }
        }
      }
      .confirmationDialog("Delete Folder?", isPresented: $isDeleteConfirmationPresented, titleVisibility: .visible) {
        Button("Delete Folder", role: .destructive, action: delete)
      } message: {
        Text("Categories in this folder will be moved to root level.")
      }
    }
    .interactiveDismissDisabled(operation.isRunning)
    .onDisappear { operation.cancel() }
    .taxonomyFailureAlert(operation)
  }

  private func save() {
    guard let writer = syncEngine.writer else { return }
    let editor = TaxonomyEditor(writer: writer, operation: operation)
    if let folder {
      editor.renameFolder(label: folder.label, name: name, loadedName: loadedName, onSuccess: { dismiss() })
    } else {
      editor.createFolder(name: name, sortOrder: allFolders.count, onSuccess: { dismiss() })
    }
  }

  private func delete() {
    guard let writer = syncEngine.writer, let folder else { return }
    TaxonomyEditor(writer: writer, operation: operation).removeFolder(label: folder.label, onSuccess: { dismiss() })
  }
}

// MARK: - Previews

@MainActor
private func editPreview<Content: View>(_ content: (ModelContext) -> Content) -> some View {
  let container = PreviewSupport.makeContainer()
  let view = content(container.mainContext)
  try? container.mainContext.save()
  return
    view
    .environment(SyncEngine.preview(account: .signedIn(username: "reader@example.com")))
    .environment(ClassificationEngine())
    .modelContainer(container)
}

@MainActor
private func previewCategory(in context: ModelContext) -> (Category, [Folder]) {
  let folder = Folder(label: "technology", displayName: "Technology", sortOrder: 0)
  let category = Category(
    label: "apple", displayName: "Apple", categoryDescription: "All news about Apple company and products.",
    sortOrder: 0, folderLabel: "technology")
  context.insert(folder)
  context.insert(category)
  return (category, [folder])
}

#Preview("Category - New") {
  editPreview { _ in CategoryEditScreen(category: nil, folders: []) }
}

#Preview("Category - Edit") {
  editPreview { context in
    let (category, folders) = previewCategory(in: context)
    return CategoryEditScreen(category: category, folders: folders)
  }
}

#Preview("Category - Saving") {
  editPreview { context in
    let (category, folders) = previewCategory(in: context)
    return CategoryEditScreen(category: category, folders: folders, operation: TaxonomyOperation(phase: .running))
  }
}

#Preview("Category - Save Failed, Largest Text") {
  editPreview { context in
    let (category, folders) = previewCategory(in: context)
    return CategoryEditScreen(
      category: category, folders: folders, operation: TaxonomyOperation(phase: .failed(.save("category"))))
  }
  .dynamicTypeSize(.accessibility5)
}

#Preview("Category - Article Count Failed") {
  editPreview { context in
    let (category, folders) = previewCategory(in: context)
    return CategoryEditScreen(
      category: category, folders: folders, operation: TaxonomyOperation(phase: .failed(.countArticles)))
  }
}

/// Mounts the reassign sheet with a plain target list and local selection.
private struct ReassignPreviewHost: View {
  let articleCount: Int
  let targetCount: Int
  let isReassigning: Bool
  @State
  private var selection = uncategorizedLabel

  var body: some View {
    let fallback = Category(
      label: uncategorizedLabel, displayName: "Uncategorized", categoryDescription: "Fallback", sortOrder: 0,
      isSystem: true)
    let others = (1..<max(1, targetCount)).map {
      Category(label: "preview_\($0)", displayName: "Category \($0)", categoryDescription: "Preview", sortOrder: $0)
    }
    CategoryReassignScreen(
      sourceDisplayName: "Apple", articleCount: articleCount, targets: [fallback] + others,
      selectedTarget: $selection, isReassigning: isReassigning, onCancel: {}, onConfirm: {})
  }
}

#Preview("Reassign - Typical") {
  ReassignPreviewHost(articleCount: 12, targetCount: 8, isReassigning: false)
    .modelContainer(PreviewSupport.makeContainer())
}

#Preview("Reassign - Single Target") {
  ReassignPreviewHost(articleCount: 1, targetCount: 1, isReassigning: false)
    .modelContainer(PreviewSupport.makeContainer())
}

#Preview("Reassign - Large N, Largest Text") {
  ReassignPreviewHost(articleCount: 47, targetCount: 22, isReassigning: false)
    .modelContainer(PreviewSupport.makeContainer())
    .dynamicTypeSize(.accessibility5)
}

#Preview("Reassign - Removing") {
  ReassignPreviewHost(articleCount: 12, targetCount: 8, isReassigning: true)
    .modelContainer(PreviewSupport.makeContainer())
}

#Preview("Folder - New") {
  editPreview { _ in FolderEditScreen(folder: nil) }
}

@MainActor
private func folderEditPreview() -> some View {
  editPreview { context in
    let folder = Folder(label: "technology", displayName: "Technology", sortOrder: 0)
    context.insert(folder)
    return FolderEditScreen(folder: folder)
  }
}

#Preview("Folder - Edit") {
  folderEditPreview()
}

#Preview("Folder - Edit, Largest Text") {
  folderEditPreview()
    .dynamicTypeSize(.accessibility5)
}

#Preview("Folder - Create Failed, Dark") {
  editPreview { _ in FolderEditScreen(folder: nil, operation: TaxonomyOperation(phase: .failed(.create("folder")))) }
    .preferredColorScheme(.dark)
}
