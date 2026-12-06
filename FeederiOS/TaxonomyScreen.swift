import SwiftData
import SwiftUI

/// The folders and categories of this iPhone, as in the Categories pane of
/// the Mac Settings. Edit mode reorders the folders, and the categories inside
/// each folder. A tap opens the editor of a folder or a category. The system
/// category has no editor and keeps its place. Reclassify All runs the
/// classification again for every article; the setup variant hides it.
struct TaxonomyScreen: View {
  /// The editor that shows in a sheet.
  enum Editor: Identifiable {
    case newFolder
    case newCategory
    case folder(Folder)
    case category(Category)

    enum ID: Hashable {
      case newFolder
      case newCategory
      case folder(PersistentIdentifier)
      case category(PersistentIdentifier)
    }

    /// The model identity, not the label: the sheet can delete the model, and
    /// a deleted model must not be read for its identity.
    var id: ID {
      switch self {
      case .newFolder: .newFolder
      case .newCategory: .newCategory
      case .folder(let folder): .folder(folder.persistentModelID)
      case .category(let category): .category(category.persistentModelID)
      }
    }
  }

  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Query(sort: \Folder.sortOrder)
  private var folders: [Folder]
  @Query(sort: \Category.sortOrder)
  private var allCategories: [Category]
  @Query(filter: #Predicate<Category> { $0.folderLabel == nil }, sort: \Category.sortOrder)
  private var rootCategories: [Category]
  @State
  private var editor: Editor?
  @State
  private var isReclassifyConfirmationPresented = false
  /// Owns the one reorder or move write in flight. A move that starts while
  /// another runs is refused, because its order comes from a stale snapshot.
  @State
  private var operation: TaxonomyOperation
  private let variant: SettingsPaneVariant

  init(variant: SettingsPaneVariant = .settings, operation: TaxonomyOperation = TaxonomyOperation()) {
    self.variant = variant
    _operation = State(initialValue: operation)
  }

  var body: some View {
    Group {
      if allCategories.isEmpty && folders.isEmpty {
        ContentUnavailableView {
          Label("No Categories", systemImage: "tag")
        } description: {
          Text("Create categories to classify your articles.")
        }
      } else {
        taxonomyList
      }
    }
    .navigationTitle("Categories")
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Menu {
          Button("New Folder", systemImage: "folder.badge.plus") { editor = .newFolder }
          Button("New Category", systemImage: "tag") { editor = .newCategory }
        } label: {
          Label("Add", systemImage: "plus")
        }
      }
      if !(allCategories.isEmpty && folders.isEmpty) {
        ToolbarItem(placement: .topBarTrailing) {
          EditButton()
        }
      }
    }
    .sheet(item: $editor) { editor in
      switch editor {
      case .newFolder: FolderEditScreen(folder: nil)
      case .newCategory: CategoryEditScreen(category: nil, folders: folders)
      case .folder(let folder): FolderEditScreen(folder: folder)
      case .category(let category): CategoryEditScreen(category: category, folders: folders)
      }
    }
    .onDisappear { operation.cancel() }
    .taxonomyFailureAlert(operation)
    .alert("Reclassify All Articles?", isPresented: $isReclassifyConfirmationPresented) {
      Button("Reclassify", role: .destructive, action: reclassifyAll)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This replaces the category assignments of all articles with the current categories.")
    }
  }

  // MARK: - List

  private var taxonomyList: some View {
    List {
      if !folders.isEmpty {
        Section("Folders") {
          ForEach(folders) { folder in
            Button {
              editor = .folder(folder)
            } label: {
              Label(folder.displayName, systemImage: "folder")
                .foregroundStyle(.primary)
            }
            .accessibilityHint("Edits the folder")
          }
          .onMove(perform: reorderFolders)
        }
      }
      ForEach(folders) { folder in
        folderSection(folder)
      }
      if !rootCategories.isEmpty {
        Section {
          ForEach(rootCategories, id: \.persistentModelID) { category in
            categoryRow(category)
              .moveDisabled(category.isSystem)
          }
          .onMove { source, destination in
            reorder(rootCategories, inFolder: nil, source: source, destination: destination)
          }
        } header: {
          if !folders.isEmpty { Text("No Folder") }
        }
      }
      if variant == .settings {
        reclassifySection
      }
    }
  }

  /// The progress of a running drain replaces the button, as on the Mac.
  private var reclassifySection: some View {
    Section {
      if classificationEngine.isClassifying {
        ProgressView {
          Text(classificationEngine.progress)
        }
      } else {
        Button("Reclassify All") { isReclassifyConfirmationPresented = true }
          .disabled(allCategories.isEmpty)
      }
    } footer: {
      Text("Runs the classification again for every article with the current categories.")
    }
  }

  private func reclassifyAll() {
    guard let writer = syncEngine.writer else { return }
    Task { await classificationEngine.reclassifyAll(writer: writer) }
  }

  /// A folder with no category shows only in the Folders section.
  @ViewBuilder
  private func folderSection(_ folder: Folder) -> some View {
    let children = allCategories.inFolder(folder.label)
    if !children.isEmpty {
      Section(folder.displayName) {
        ForEach(children, id: \.persistentModelID) { category in
          categoryRow(category)
        }
        .onMove { source, destination in
          reorder(children, inFolder: folder.label, source: source, destination: destination)
        }
      }
    }
  }

  @ViewBuilder
  private func categoryRow(_ category: Category) -> some View {
    let row = TaxonomyCategoryRow(displayName: category.displayName, description: category.categoryDescription)
    if category.isSystem {
      row
    } else {
      Button {
        editor = .category(category)
      } label: {
        row
      }
      .accessibilityHint("Edits the category")
      .contextMenu {
        moveToFolderMenu(for: category)
      }
    }
  }

  /// An unavailable destination is hidden, not disabled.
  @ViewBuilder
  private func moveToFolderMenu(for category: Category) -> some View {
    Menu("Move to Folder", systemImage: "folder") {
      if category.folderLabel != nil {
        Button("No Folder") { moveCategory(category, toFolder: nil) }
      }
      ForEach(folders.filter { $0.label != category.folderLabel }) { folder in
        Button(folder.displayName) { moveCategory(category, toFolder: folder.label) }
      }
    }
  }

  // MARK: - Writes

  private var taxonomyEditor: TaxonomyEditor? {
    syncEngine.writer.map { TaxonomyEditor(writer: $0, operation: operation) }
  }

  private func reorderFolders(source: IndexSet, destination: Int) {
    taxonomyEditor?.reorderFolders(folders.map(\.label), source: source, destination: destination)
  }

  private func reorder(_ categories: [Category], inFolder folderLabel: String?, source: IndexSet, destination: Int) {
    taxonomyEditor?.reorderCategories(
      categories.map(\.label), inFolder: folderLabel, source: source, destination: destination)
  }

  private func moveCategory(_ category: Category, toFolder folderLabel: String?) {
    guard !category.isSystem else { return }
    taxonomyEditor?.moveCategory(
      label: category.label, toFolder: folderLabel,
      sortOrder: TaxonomyEditor.appendedSortOrder(inFolder: folderLabel, among: allCategories))
  }
}

/// One category in the taxonomy list: the name, and the start of the
/// description that the classification reads.
private struct TaxonomyCategoryRow: View {
  let displayName: String
  let description: String

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(displayName)
        .foregroundStyle(.primary)
      if !description.isEmpty {
        Text(description)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

// MARK: - Previews

@MainActor
private func taxonomyPreview(
  variant: SettingsPaneVariant = .settings, operation: TaxonomyOperation = TaxonomyOperation(),
  classification: ClassificationEngine = ClassificationEngine(), seed: (ModelContext) -> Void
) -> some View {
  let container = PreviewSupport.makeContainer()
  seed(container.mainContext)
  try? container.mainContext.save()
  let engine = SyncEngine.preview(account: .signedIn(username: "reader@example.com"))
  return NavigationStack {
    TaxonomyScreen(variant: variant, operation: operation)
  }
  .environment(engine)
  .environment(classification)
  .modelContainer(container)
}

@MainActor
private func seedTaxonomy(_ context: ModelContext) {
  context.insert(Folder(label: "technology", displayName: "Technology", sortOrder: 0))
  context.insert(Folder(label: "gaming", displayName: "Gaming", sortOrder: 1))
  context.insert(
    Category(
      label: "apple", displayName: "Apple", categoryDescription: "Apple company news and products.", sortOrder: 0,
      folderLabel: "technology"))
  context.insert(
    Category(
      label: "ai", displayName: "AI", categoryDescription: "AI and machine learning news.", sortOrder: 1,
      folderLabel: "technology"))
  context.insert(
    Category(label: "world_news", displayName: "World News", categoryDescription: "Global policy news.", sortOrder: 0))
  context.insert(
    Category(
      label: uncategorizedLabel, displayName: "Uncategorized",
      categoryDescription: "Use only when no other category clearly matches.", sortOrder: 1, isSystem: true))
}

#Preview("Categories") {
  taxonomyPreview(seed: seedTaxonomy)
}

#Preview("Categories - Setup") {
  taxonomyPreview(variant: .setup, seed: seedTaxonomy)
}

#Preview("Categories - Empty") {
  taxonomyPreview(seed: { _ in })
}

#Preview("Categories - Reclassifying") {
  let classification = ClassificationEngine()
  classification.applyPreviewState(
    isClassifying: true, progress: "Categorizing 12/200 (Apple FM)", classifiedCount: 12, totalToClassify: 200)
  return taxonomyPreview(classification: classification, seed: seedTaxonomy)
}

#Preview("Categories - Move Failed") {
  taxonomyPreview(operation: TaxonomyOperation(phase: .failed(.move("folder"))), seed: seedTaxonomy)
}

#Preview("Categories - Largest Text, Dark") {
  taxonomyPreview(seed: seedTaxonomy)
    .dynamicTypeSize(.accessibility5)
    .preferredColorScheme(.dark)
}
