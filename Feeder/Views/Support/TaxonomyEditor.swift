import Foundation
import SwiftUI

/// The folder and category writes of the taxonomy screens of both apps. A
/// write submits one step to `operation`, so a refused or failed step never
/// runs `onSuccess`. A name keeps its inner spaces; the editor trims spaces
/// and tabs at both ends of a name and a description. A category create or
/// edit with an empty description returns before it submits a step: it
/// writes nothing and does not run `onSuccess`, also when the edit form is
/// untouched. A cloud decision model refuses an empty description.
@MainActor
struct TaxonomyEditor {
  let writer: DataWriter
  let operation: TaxonomyOperation

  /// True when `name` holds a character other than a space or a tab.
  nonisolated static func isValidName(_ name: String) -> Bool {
    isValidTaxonomyName(name)
  }

  /// True when `description` holds a character other than a space or a tab.
  nonisolated static func isValidDescription(_ description: String) -> Bool {
    !trimmed(description).isEmpty
  }

  /// The sort order of a category that joins `folderLabel` (`nil` is the
  /// root): after the categories that are already there.
  static func appendedSortOrder(inFolder folderLabel: String?, among categories: [Category]) -> Int {
    if let folderLabel { return categories.inFolder(folderLabel).count }
    return categories.atRoot.count
  }

  /// The categories that can take the articles of the removed `label`. The
  /// removed category is excluded; the system fallback stays, because it is
  /// the intended target.
  static func reassignTargets(removing label: String, from categories: [Category]) -> [Category] {
    categories.filter { $0.label != label }
  }

  /// The text of the removal confirmation for a category that holds
  /// `articleCount` articles.
  nonisolated static func reassignMessage(sourceDisplayName: String, articleCount: Int) -> String {
    let noun = articleCount == 1 ? "article" : "articles"
    return
      "All \(articleCount) \(noun) will be moved to the category you choose below. \u{201C}\(sourceDisplayName)\u{201D} will then be removed. This can't be undone."
  }

  private nonisolated static func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespaces)
  }

  // MARK: - Categories

  /// A committed category create, edit, or removal restarts the drain of
  /// `classification` before `onSuccess` runs, so a fix ends a blocked drain at
  /// once (`STACK.md → Cloud classification`).
  private func definitionsChanged(_ classification: ClassificationEngine, then onSuccess: @escaping () -> Void)
    -> () -> Void
  {
    let writer = writer
    return {
      classification.configurationChanged(writer: writer)
      onSuccess()
    }
  }

  func createCategory(
    name: String, description: String, folderLabel: String?, sortOrder: Int, restarting classification: ClassificationEngine,
    onSuccess: @escaping () -> Void
  ) {
    let description = Self.trimmed(description)
    guard Self.isValidDescription(description) else { return }
    let onCommit = definitionsChanged(classification, then: onSuccess)
    let displayName = Self.trimmed(name)
    let label = makeUniqueLabel(from: displayName, fallbackPrefix: "category")
    let writer = writer
    operation.submit(
      failure: .create("category"),
      work: {
        try await writer.addCategory(
          label: label, displayName: displayName, description: description, sortOrder: sortOrder,
          folderLabel: folderLabel)
      },
      onSuccess: { onCommit() }
    )
  }

  /// The fields of a category form: as the form loaded them, or as the user
  /// left them.
  struct CategoryFields: Equatable {
    let name: String
    let description: String
    let folderLabel: String?
  }

  /// Writes only the parts that differ from `loaded`, so an untouched field
  /// never writes back a value that the taxonomy sync changed while the form
  /// was open. An untouched form writes nothing. When the folder move fails
  /// after the field update, the fields stay saved; a retry repeats both
  /// writes, and the field update is idempotent.
  func updateCategory(
    label: String, fields: CategoryFields, loaded: CategoryFields, sortOrder: Int,
    restarting classification: ClassificationEngine, onSuccess: @escaping () -> Void
  ) {
    let displayName = Self.trimmed(fields.name)
    let description = Self.trimmed(fields.description)
    guard Self.isValidDescription(description) else { return }
    let changesFields = displayName != Self.trimmed(loaded.name) || description != Self.trimmed(loaded.description)
    let movesFolder = fields.folderLabel != loaded.folderLabel
    guard changesFields || movesFolder else {
      onSuccess()
      return
    }
    let onCommit = definitionsChanged(classification, then: onSuccess)
    let folderLabel = fields.folderLabel
    let writer = writer
    operation.submit(
      failure: .save("category"),
      work: {
        if changesFields {
          try await writer.updateCategoryFields(label: label, displayName: displayName, description: description)
        }
        if movesFolder {
          try await writer.moveCategoryToFolder(label: label, folderLabel: folderLabel, sortOrder: sortOrder)
        }
      },
      onSuccess: { onCommit() }
    )
  }

  /// Count the articles of the category first. With none, the category goes
  /// at once and `onRemoved` runs, because there is nothing to confirm. With
  /// some, `onArticlesFound` gets the count and the caller asks for a move
  /// target. A failed count stops the removal: it is no evidence of zero.
  func beginCategoryRemoval(
    label: String, restarting classification: ClassificationEngine, onRemoved: @escaping () -> Void,
    onArticlesFound: @escaping (Int) -> Void
  ) {
    let onCommit = definitionsChanged(classification, then: onRemoved)
    let writer = writer
    let operation = operation
    operation.submit(
      failure: .countArticles,
      work: { try await writer.countEntries(primaryCategoryLabel: label) },
      onSuccess: { count in
        guard count == 0 else {
          onArticlesFound(count)
          return
        }
        operation.submit(
          failure: .remove("category"),
          work: { try await writer.deleteCategory(label: label) },
          onSuccess: { onCommit() }
        )
      }
    )
  }

  /// Move every article of `label` to `targetLabel` and remove `label`, in one
  /// commit. A typed reassign error shows its own text.
  func removeCategory(
    label: String, movingArticlesTo targetLabel: String, restarting classification: ClassificationEngine,
    onFailure: @escaping () -> Void, onSuccess: @escaping () -> Void
  ) {
    let onCommit = definitionsChanged(classification, then: onSuccess)
    let writer = writer
    operation.submit(
      failure: { error in
        guard let error = error as? CategoryReassignError else { return .remove("category") }
        return TaxonomyEditFailure(title: "Couldn't remove category", message: error.localizedDescription)
      },
      work: { _ = try await writer.removeCategoryAndReassignArticles(label, to: targetLabel) },
      onFailure: { onFailure() },
      onSuccess: { onCommit() }
    )
  }

  /// `labels` is the current order of the categories in `folderLabel`.
  func reorderCategories(_ labels: [String], inFolder folderLabel: String?, source: IndexSet, destination: Int) {
    var ordered = labels
    ordered.move(fromOffsets: source, toOffset: destination)
    let writer = writer
    operation.submit(
      failure: .move("category"),
      work: { try await writer.reorderCategories(inFolder: folderLabel, orderedLabels: ordered) }
    )
  }

  func moveCategory(label: String, toFolder folderLabel: String?, sortOrder: Int) {
    let writer = writer
    operation.submit(
      failure: .move("category"),
      work: { try await writer.moveCategoryToFolder(label: label, folderLabel: folderLabel, sortOrder: sortOrder) }
    )
  }

  // MARK: - Folders

  func createFolder(name: String, sortOrder: Int, onSuccess: @escaping () -> Void) {
    let displayName = Self.trimmed(name)
    let label = makeUniqueLabel(from: displayName, fallbackPrefix: "folder")
    let writer = writer
    operation.submit(
      failure: .create("folder"),
      work: { try await writer.addFolder(label: label, displayName: displayName, sortOrder: sortOrder) },
      onSuccess: { onSuccess() }
    )
  }

  /// A name equal to `loadedName`, the name that the form loaded, writes
  /// nothing.
  func renameFolder(label: String, name: String, loadedName: String, onSuccess: @escaping () -> Void) {
    let displayName = Self.trimmed(name)
    guard displayName != Self.trimmed(loadedName) else {
      onSuccess()
      return
    }
    let writer = writer
    operation.submit(
      failure: .save("folder"),
      work: { try await writer.updateFolderFields(label: label, displayName: displayName) },
      onSuccess: { onSuccess() }
    )
  }

  /// The categories of the folder move to the root.
  func removeFolder(label: String, onSuccess: @escaping () -> Void) {
    let writer = writer
    operation.submit(
      failure: .remove("folder"),
      work: { try await writer.deleteFolder(label: label) },
      onSuccess: { onSuccess() }
    )
  }

  /// `labels` is the current folder order.
  func reorderFolders(_ labels: [String], source: IndexSet, destination: Int) {
    var ordered = labels
    ordered.move(fromOffsets: source, toOffset: destination)
    saveFolderOrder(ordered)
  }

  /// Store `orderedLabels` as the folder order.
  func saveFolderOrder(_ orderedLabels: [String], onSuccess: @escaping () -> Void = {}) {
    let writer = writer
    operation.submit(
      failure: .move("folder"),
      work: { try await writer.reorderFolders(orderedLabels: orderedLabels) },
      onSuccess: { onSuccess() }
    )
  }
}
