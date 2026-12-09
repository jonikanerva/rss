import Foundation
import Testing

@testable import Feeder

// MARK: - buildClassificationInstructions

struct ClassificationInstructionsTests {
  @Test
  func promptShowsFlatList() {
    let categories = [
      CategoryDefinition(label: "apple", description: "Apple news", folderLabel: "technology"),
      CategoryDefinition(label: "world", description: "World news"),
    ]
    let instructions = buildClassificationInstructions(from: categories)

    #expect(instructions.contains("- apple: Apple news"))
    #expect(instructions.contains("- world: World news"))
    // No indentation — flat list
    #expect(!instructions.contains("  - "))
  }

  @Test
  func emptyCategories() {
    let instructions = buildClassificationInstructions(from: [])
    #expect(instructions.contains("Categories:"))
  }

  @Test
  func instructionsContainSingleCategoryDirective() {
    let categories = [
      CategoryDefinition(label: "tech", description: "Tech")
    ]
    let instructions = buildClassificationInstructions(from: categories)
    #expect(instructions.contains("Assign the single best matching category"))
  }

  @Test
  func instructionsIncludeUncategorized() {
    let categories = [
      CategoryDefinition(label: "tech", description: "Tech")
    ]
    let instructions = buildClassificationInstructions(from: categories)
    #expect(instructions.contains("- uncategorized:"))
  }

  @Test
  func instructionsDoNotMentionMultipleCategories() {
    let categories = [
      CategoryDefinition(label: "tech", description: "Tech")
    ]
    let instructions = buildClassificationInstructions(from: categories)
    #expect(!instructions.contains("Prefer fewer categories"))
    #expect(!instructions.contains("subcategories over parents"))
  }
}

// MARK: - applyConfidenceGate

struct ConfidenceGateTests {
  @Test
  func highLLMConfidenceKeepsLabel() {
    #expect(applyConfidenceGate(label: "apple", llmConfidence: 0.8) == "apple")
  }

  @Test
  func atThresholdKeepsLabel() {
    #expect(applyConfidenceGate(label: "gaming", llmConfidence: 0.3) == "gaming")
  }

  @Test
  func justBelowThresholdGates() {
    #expect(applyConfidenceGate(label: "gaming", llmConfidence: 0.29) == uncategorizedLabel)
  }

  @Test
  func uncategorizedStaysUncategorized() {
    #expect(applyConfidenceGate(label: uncategorizedLabel, llmConfidence: 0.1) == uncategorizedLabel)
    #expect(applyConfidenceGate(label: uncategorizedLabel, llmConfidence: 0.9) == uncategorizedLabel)
  }
}

// MARK: - shouldSkipClassification

struct InputValidationGateTests {
  @Test
  func emptyTitleAndBodySkips() {
    #expect(shouldSkipClassification(title: "Untitled", body: "") == true)
  }

  @Test
  func emptyTitleAndWhitespaceBodySkips() {
    #expect(shouldSkipClassification(title: "Untitled", body: "   \n\t  ") == true)
  }

  @Test
  func realTitleWithEmptyBodyDoesNotSkip() {
    #expect(shouldSkipClassification(title: "Apple announces M5", body: "") == false)
  }

  @Test
  func untitledWithBodyDoesNotSkip() {
    #expect(shouldSkipClassification(title: "Untitled", body: "Some article content here") == false)
  }

  @Test
  func realTitleAndBodyDoesNotSkip() {
    #expect(shouldSkipClassification(title: "Breaking News", body: "Details about the event") == false)
  }
}
