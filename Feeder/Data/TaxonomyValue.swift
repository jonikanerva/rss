import Foundation

/// True when `name` holds a character other than a space or a tab. The
/// taxonomy editors and a received taxonomy value use the same rule.
nonisolated func isValidTaxonomyName(_ name: String) -> Bool {
  !name.trimmingCharacters(in: .whitespaces).isEmpty
}

/// The whole taxonomy of one device: the one value that the taxonomy sync
/// writes to iCloud key-value storage (`STACK.md § 5 → Taxonomy sync`). A
/// folder and a category keep their `label` on every device, so the label is
/// the identity. The fallback category travels only with its description and
/// keywords: each device keeps its other fields. Article data, assignments,
/// read state, credentials, and classification settings never go in the value.
nonisolated struct TaxonomyValue: Codable, Equatable, Sendable {
  struct Folder: Codable, Equatable, Sendable {
    let label: String
    let displayName: String
    let sortOrder: Int
  }

  struct Category: Codable, Equatable, Sendable {
    let label: String
    let displayName: String
    let description: String
    let keywords: [String]
    let sortOrder: Int
    /// `nil` is the root.
    let folderLabel: String?
  }

  struct Fallback: Codable, Equatable, Sendable {
    let description: String
    let keywords: [String]
  }

  /// A device that reads another format applies nothing.
  static let currentFormat = 1
  /// Apple limits one value to 1 MB. This is the lower reading of that limit.
  static let maximumEncodedBytes = 1_000_000

  let format: Int
  /// Sorted by label, so two equal taxonomies encode to equal bytes.
  let folders: [Folder]
  /// Sorted by label. Holds no fallback category.
  let categories: [Category]
  let fallback: Fallback

  init(folders: [Folder], categories: [Category], fallback: Fallback) {
    self.format = Self.currentFormat
    self.folders = folders.sorted { $0.label < $1.label }
    self.categories = categories.sorted { $0.label < $1.label }
    self.fallback = fallback
  }

  enum DecodeFailure: Error, Equatable {
    case notJSON
    case otherFormat
    case invalid(TaxonomyValueViolation)
  }

  /// One bad item refuses the whole value.
  static func decode(_ data: Data) -> Result<TaxonomyValue, DecodeFailure> {
    guard let header = try? JSONDecoder().decode(FormatHeader.self, from: data) else { return .failure(.notJSON) }
    guard header.format == currentFormat else { return .failure(.otherFormat) }
    guard let value = try? JSONDecoder().decode(TaxonomyValue.self, from: data) else { return .failure(.notJSON) }
    if let violation = value.violation { return .failure(.invalid(violation)) }
    return .success(TaxonomyValue(folders: value.folders, categories: value.categories, fallback: value.fallback))
  }

  func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

  /// The first broken rule, or `nil` for a valid value.
  var violation: TaxonomyValueViolation? {
    let folderLabels = folders.map(\.label)
    let categoryLabels = categories.map(\.label)
    let isBlank = { (label: String) in label.allSatisfy(\.isWhitespace) }
    if folderLabels.contains(where: isBlank) || categoryLabels.contains(where: isBlank) { return .blankLabel }
    if Set(folderLabels).count != folderLabels.count || Set(categoryLabels).count != categoryLabels.count {
      return .duplicateLabel
    }
    if categoryLabels.contains(uncategorizedLabel) { return .fallbackInCategories }
    if !folders.allSatisfy({ isValidTaxonomyName($0.displayName) })
      || !categories.allSatisfy({ isValidTaxonomyName($0.displayName) })
    {
      return .blankName
    }
    let knownFolders = Set(folderLabels)
    if categories.contains(where: { $0.folderLabel.map { !knownFolders.contains($0) } ?? false }) {
      return .unknownFolder
    }
    return nil
  }

  private struct FormatHeader: Decodable {
    let format: Int
  }
}

/// Why a taxonomy value is invalid. Each case is a fixed log reason with no
/// user data.
nonisolated enum TaxonomyValueViolation: String, Error, Equatable, Sendable {
  case blankLabel
  case duplicateLabel
  case fallbackInCategories
  case blankName
  case unknownFolder
}
