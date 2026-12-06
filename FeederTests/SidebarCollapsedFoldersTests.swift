import Foundation
import SwiftUI
import Testing

@testable import Feeder

struct SidebarCollapsedFoldersTests {
  @Test
  func defaultInitIsEmptyMeaningEverythingExpanded() {
    let store = SidebarCollapsedFolders()
    #expect(store.labels.isEmpty)
    #expect(!store.contains("technology"))
  }

  @Test
  func setCollapsedTogglesMembership() {
    var store = SidebarCollapsedFolders()
    store.set("technology", collapsed: true)
    #expect(store.contains("technology"))
    store.set("technology", collapsed: false)
    #expect(!store.contains("technology"))
  }

  @Test
  func rawValueRoundTrip() {
    var store = SidebarCollapsedFolders()
    store.set("technology", collapsed: true)
    store.set("world", collapsed: true)
    let raw = store.rawValue
    let restored = SidebarCollapsedFolders(rawValue: raw)
    #expect(restored?.labels == store.labels)
  }

  @Test
  func rawValueIsStableJSON() {
    // Deterministic ordering — array sorted before encoding — so two stores
    // with the same labels produce identical AppStorage strings.
    var a = SidebarCollapsedFolders()
    a.set("b", collapsed: true)
    a.set("a", collapsed: true)
    var b = SidebarCollapsedFolders()
    b.set("a", collapsed: true)
    b.set("b", collapsed: true)
    #expect(a.rawValue == b.rawValue)
  }

  @Test
  func invalidRawValueReturnsNil() {
    #expect(SidebarCollapsedFolders(rawValue: "not-json") == nil)
  }

  @Test
  func isExpandedIsTheInverseOfCollapsed() {
    var store = SidebarCollapsedFolders()
    #expect(store[isExpanded: "technology"])
    store[isExpanded: "technology"] = false
    #expect(store.labels == ["technology"])
    #expect(store[isExpanded: "media"])
    store[isExpanded: "technology"] = true
    #expect(store.labels.isEmpty)
  }

  @Test
  @MainActor
  func expansionBindingWritesThroughTheOuterBinding() {
    let box = CollapsedFoldersBox()
    let outer = Binding(get: { box.value }, set: { box.value = $0 })
    let technology = outer[isExpanded: "technology"]
    #expect(technology.wrappedValue)

    technology.wrappedValue = false
    #expect(box.value.labels == ["technology"])
    #expect(!outer[isExpanded: "technology"].wrappedValue)
    #expect(outer[isExpanded: "media"].wrappedValue)

    technology.wrappedValue = true
    #expect(box.value.labels.isEmpty)
  }
}

private final class CollapsedFoldersBox {
  var value = SidebarCollapsedFolders()
}
