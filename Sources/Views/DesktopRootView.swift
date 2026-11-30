import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct DesktopRootView: View {
  @Environment(\.openSettings) private var openSettings
  @FocusState private var isRenameFieldFocused: Bool
  @Bindable var store: TeleportNodeStore
  @Bindable var settings: SettingsStore
  @Bindable var library: NodeLibraryStore
  let shortcuts: ShortcutStore
  @SceneStorage("desktop.searchText") private var searchText = ""
  @SceneStorage("desktop.selectedGroup") private var selectedGroup = Self.allGroups
  @State private var browserSelectedNodeID: String?
  @State private var browserSelectedRowID: String?
  @State private var collapsedSectionIDs = Set<String>()
  @State private var fileTransferDirection: FileTransferDirection?
  @State private var fileTransferMessage: String?
  @State private var fileTransferOperation: TeleportFileTransferOperation?
  @State private var fileTransferProgress: Double?
  @State private var fileProgress: [Int: Double] = [:]
  @State private var fileErrors: [Int: String] = [:]
  @State private var fileTransferToastMessage: String?
  @State private var isTransferringFile = false
  @State private var isLoginSheetPresented = false
  @State private var remoteFilePath = "~/"
  @State private var renamedNodeID: String?
  @State private var renamedNodeName = ""
  @State private var renamedTabID: UUID?
  @State private var renamedTabName = ""
  @State private var editedGroupIconGroup: String?
  @State private var editedGroupIcon = ""
  @State private var hoveredHeaderGroup: String?
  @State private var uploadURLs: [URL] = []
  @State private var terminalFocusToken = 0
  @State private var tabStore = DesktopTabStore()
  @State private var isCommandPalettePresented = false
  @State private var draggedTabID: UUID?
  /// How far the cursor has dragged the tab from where it started.
  @State private var dragOffset: CGFloat = 0
  /// Slot the dragged tab would land in; neighbours slide aside to make room for it.
  @State private var dragTarget: Int?
  @State private var isSettling = false
  @State private var tabWidths: [UUID: CGFloat] = [:]
  private static let tabSpacing: CGFloat = 6
  private static let tabStripSpace = "tabStrip"
  @State private var isCommandHeld = false
  @State private var commandHoldTask: Task<Void, Never>?
  @State private var isNewTabPicker = false
  @State private var commandStore = NodeCommandStore()
  @State private var isRunCommandPresented = false
  @State private var isNotesPresented = false
  @State private var columnVisibility: NavigationSplitViewVisibility = .all
  @State private var commandTargetIDs = Set<String>()

  private static let allGroups = "__all_groups__"

  var body: some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      sidebar
        .navigationSplitViewColumnWidth(min: 320, ideal: 360)
    } detail: {
      VStack(spacing: 0) {
        sessionTabStrip
        detail
      }
      .inspector(isPresented: $isNotesPresented) {
        NotesPanelView(onRun: activeTab.map { tab in { tab.terminalStore.terminalController.sendInput($0) } })
          .inspectorColumnWidth(min: 260, ideal: 340, max: 700)
      }
    }
    .background(
      WindowTabConfigurationView(
        title: "Teleport Desktop",
        actionForEvent: shortcuts.action(for:),
        onAction: performShortcut,
        onTabNumber: { tabStore.selectTab(number: $0) },
        onCommandHeld: setCommandHeld
      )
    )
    .overlay(alignment: .bottomTrailing) {
      if let fileTransferToastMessage {
        FileTransferToast(message: fileTransferToastMessage)
          .padding(20)
          .transition(.move(edge: .trailing).combined(with: .opacity))
      }
    }
    .overlay {
      if isCommandPalettePresented {
        CommandPaletteView(items: commandPaletteItems, onDismiss: dismissCommandPalette)
          .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.15), value: isCommandPalettePresented)
    .animation(.easeInOut(duration: 0.2), value: fileTransferToastMessage)
    .preferredColorScheme(settings.interfaceTheme.colorScheme)
    .toolbar {
      ToolbarItemGroup {
        Button {
          toggleCommandPalette()
        } label: {
          Label("Command Palette", systemImage: "command")
        }
        .help("Command Palette (\(shortcuts.shortcut(for: .commandPalette)?.label ?? "unassigned"))")

        Button {
          Task {
            await store.refresh(using: settings, forceRefresh: true)
            reconcileSelection()
          }
        } label: {
          Label("Refresh", systemImage: "arrow.clockwise")
        }
        .disabled(store.isLoading)

        Button {
          presentLoginSheet()
        } label: {
          Label("Login", systemImage: "person.badge.key")
        }

        Button {
          isNotesPresented.toggle()
        } label: {
          Label("Notes", systemImage: "sidebar.right")
        }
        .help("Markdown notes")

        Button {
          showTerminalSearch()
        } label: {
          Label("Find", systemImage: "magnifyingglass")
        }
        .disabled(activeTab == nil)

        Button {
          NSApp.activate(ignoringOtherApps: true)
          openSettings()
        } label: {
          Label("Settings", systemImage: "gearshape")
        }
      }

      ToolbarItem(placement: .automatic) {
        if store.isLoading {
          ProgressView()
            .controlSize(.small)
        }
      }
    }
    .task {
      guard !store.isLoading else {
        return
      }

      await store.refreshIfNeeded(using: settings)
      reconcileSelection()
    }
    .onChange(of: settings.groupingLabelKey) {
      selectedGroup = Self.allGroups
      reconcileSelection()
    }
    .onChange(of: store.nodes) {
      reconcileSelection()
    }
    .onChange(of: searchText) {
      reconcileSelection()
    }
    .onChange(of: selectedGroup) {
      reconcileSelection()
    }
    .onChange(of: tabStore.selectedTabID) {
      syncSidebarSelectionToActiveTab()
      reconcileSelection()
      requestTerminalFocus()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
      // Don't leave sessions open on the servers when the app quits.
      tabStore.tabs.forEach { $0.terminalStore.terminalController.terminate() }
    }
    .sheet(isPresented: $isLoginSheetPresented, onDismiss: loginSheetDismissed) {
      TeleportLoginSheet(store: store, settings: settings)
    }
    .sheet(isPresented: $isRunCommandPresented) {
      RunCommandView(store: commandStore, targets: commandTargets, selection: $commandTargetIDs)
    }
    .sheet(item: $fileTransferDirection) { direction in
      FileTransferView(
        direction: direction,
        remotePath: $remoteFilePath,
        uploadURLs: uploadURLs,
        isTransferring: isTransferringFile,
        message: fileTransferMessage,
        progress: fileTransferProgress,
        fileProgress: fileProgress,
        fileErrors: fileErrors,
        onCancel: cancelFileTransfer,
        onChooseFiles: chooseUploadFiles,
        onDropFiles: addUploadURLs,
        onRemoveFile: removeUploadURL,
        onChooseDownloadDirectory: downloadFile,
        onUpload: uploadFiles
      )
    }
    .alert("Rename Server", isPresented: renameAlertIsPresented) {
      TextField("Server name", text: $renamedNodeName)
        .focused($isRenameFieldFocused)

      Button("Cancel", role: .cancel) {
        isRenameFieldFocused = false
        renamedNodeID = nil
      }

      Button("Rename") {
        applyNodeRename()
      }
    } message: {
      Text("Leave the name empty to restore the original hostname.")
    }
    .alert("Rename Tab", isPresented: Binding(
      get: { renamedTabID != nil },
      set: { if !$0 { renamedTabID = nil } }
    )) {
      TextField("Tab name", text: $renamedTabName)

      Button("Cancel", role: .cancel) {}

      Button("Rename") {
        let name = renamedTabName.trimmingCharacters(in: .whitespacesAndNewlines)
        tabStore.tabs.first { $0.id == renamedTabID }?.customTitle = name.isEmpty ? nil : name
      }
    } message: {
      Text("Leave the name empty to restore the original title.")
    }
    .alert("Group Icon", isPresented: groupIconAlertIsPresented) {
      TextField("Emoji or SF Symbol", text: $editedGroupIcon)

      Button("Cancel", role: .cancel) {
        editedGroupIconGroup = nil
      }

      Button("Save") {
        applyGroupIconEdit()
      }
    } message: {
      Text("Enter an emoji (e.g. 🇺🇸) or an SF Symbol name (e.g. globe.americas). Press ⌃⌘Space for the emoji picker. Leave empty to remove the icon.")
    }
  }

  @ViewBuilder
  private var sessionTabStrip: some View {
    if !tabStore.tabs.isEmpty {
      HStack(spacing: 8) {
        ScrollViewReader { proxy in
          ScrollView(.horizontal) {
            HStack(spacing: Self.tabSpacing) {
              ForEach(Array(tabStore.tabs.enumerated()), id: \.element.id) { index, tab in
                DesktopTabPillView(
                  title: tab.displayTitle,
                  icon: groupIcon(forNodeID: tab.terminalStore.connectedNodeID ?? tab.selectedNodeID),
                  isSelected: tab.id == tabStore.selectedTabID,
                  size: settings.tabSize,
                  shortcutNumber: isCommandHeld && index < 9 ? index + 1 : nil,
                  onSelect: {
                    tabStore.selectTab(id: tab.id)
                  },
                  onClose: {
                    closeTab(tab)
                  }
                )
                .id(tab.id)
                .frame(minWidth: 120, maxWidth: 220)
                .help(tab.displayTitle)
                .contextMenu {
                  Button("Rename Tab…") {
                    renamedTabID = tab.id
                    renamedTabName = tab.displayTitle
                  }
                }
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { tabWidths[tab.id] = $0 }
                .offset(x: draggedTabID == tab.id ? dragOffset : neighbourShift(forTabAt: index))
                // The dragged tab must track the cursor exactly; only the settle at the end may animate.
                .transaction(value: dragOffset) { if !isSettling { $0.animation = nil } }
                .scaleEffect(draggedTabID == tab.id && !isSettling ? 1.04 : 1)
                .shadow(color: .black.opacity(draggedTabID == tab.id && !isSettling ? 0.25 : 0), radius: 6, y: 2)
                .zIndex(draggedTabID == tab.id ? 1 : 0)
                .gesture(reorderGesture(for: tab))
                .transition(.scale(scale: 0.85).combined(with: .opacity))
              }
            }
            .coordinateSpace(name: Self.tabStripSpace)
            .animation(.snappy(duration: 0.25), value: tabStore.tabs.count)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
          }
          .scrollIndicators(.hidden)
          .fixedSize(horizontal: false, vertical: true)
          .onChange(of: tabStore.selectedTabID, initial: true) {
            if let selectedID = tabStore.selectedTabID {
              withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(selectedID) }
            }
          }
          .onChange(of: tabStore.tabs.map(\.id)) {
            // Not while dragging: the strip must stay put under the cursor.
            if draggedTabID == nil, let selectedID = tabStore.selectedTabID {
              withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(selectedID) }
            }
          }
        }

        Menu {
          ForEach(tabStore.tabs) { tab in
            Button {
              tabStore.selectTab(id: tab.id)
            } label: {
              if tab.id == tabStore.selectedTabID {
                Label(tab.displayTitle, systemImage: "checkmark")
              } else {
                Text(tab.displayTitle)
              }
            }
          }
        } label: {
          Label("\(tabStore.tabs.count)", systemImage: "list.bullet")
        }
        .fixedSize()
        .help("All open tabs")
        .accessibilityLabel("All open tabs (\(tabStore.tabs.count))")
        .padding(.trailing, 8)
      }
      .background(.bar)
      Divider()
    }
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 12) {
        Text(store.session.cluster ?? "Teleport")
          .font(.title3.weight(.semibold))

        Text(statusLine)
          .font(.caption)
          .foregroundStyle(.secondary)

        TextField("Search host, address or label", text: $searchText)
          .textFieldStyle(.roundedBorder)

        HStack {
          if let groupingKey = settings.normalizedGroupingLabelKey {
            Picker("Group", selection: $selectedGroup) {
              Text("All \(groupingKey)").tag(Self.allGroups)

              ForEach(groupValues, id: \.self) { value in
                GroupTitleView(title: value, icon: library.groupIcon(for: value, scopeKey: libraryScopeKey))
                  .tag(value)
              }
            }
            .pickerStyle(.menu)
          } else {
            Text("Grouping disabled")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          Spacer()

          Button {
            toggleAllSections()
          } label: {
            Image(systemName: areAllSectionsCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
          }
          .buttonStyle(.borderless)
          .disabled(sections.isEmpty)
          .help(areAllSectionsCollapsed ? "Expand All Groups" : "Collapse All Groups")

          Text("\(filteredNodes.count) servers")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .padding(16)

      if let errorMessage = store.errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
          .padding(.horizontal, 16)
          .padding(.bottom, 12)
      }

      Divider()
        .padding(.top, 6)
        .padding(.bottom, 8)

      Group {
        if store.isLoading && store.nodes.isEmpty {
          VStack(spacing: 12) {
            Spacer()
            ProgressView("Loading Teleport nodes...")
            Spacer()
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredNodes.isEmpty {
          ContentUnavailableView(
            "No servers found",
            systemImage: "server.rack",
            description: Text(emptyStateText)
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          List(selection: selectedNodeBinding) {
            ForEach(sections) { section in
              Section(isExpanded: sectionIsExpandedBinding(for: section.id)) {
                ForEach(section.nodes) { node in
                  DesktopServerRowView(
                    node: node,
                    name: library.name(for: node, scopeKey: libraryScopeKey),
                    groupingKey: settings.normalizedGroupingLabelKey,
                    groupIcon: groupIcon(for: node),
                    resolvedLogin: resolvedLogin(for: node),
                    isFavorite: library.isFavorite(nodeID: node.id, scopeKey: libraryScopeKey),
                    onToggleFavorite: {
                      toggleFavorite(for: node)
                    }
                  )
                  .tag(rowID(sectionID: section.id, nodeID: node.id))
                  .contentShape(Rectangle())
                  .listRowInsets(
                    EdgeInsets(top: 6, leading: 26, bottom: 6, trailing: 10)
                  )
                }
              } header: {
                GroupTitleView(
                  title: section.title,
                  icon: section.groupValue.flatMap { library.groupIcon(for: $0, scopeKey: libraryScopeKey) }
                )
                  .textCase(nil)
                  .font(.system(size: 15, weight: .bold))
                  .foregroundStyle(.primary)
                  .padding(.top, 8)
                  .padding(.bottom, 2)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .contentShape(Rectangle())
                  .onTapGesture {
                    toggleSection(section.id)
                  }
                  .onHover { isHovering in
                    // The list-level context menu swallows header right-clicks, so it reads this to target the group.
                    if isHovering {
                      hoveredHeaderGroup = section.groupValue
                    } else if hoveredHeaderGroup == section.groupValue {
                      hoveredHeaderGroup = nil
                    }
                  }
                  .padding(.leading, 6)
              }
            }
          }
          .listStyle(.sidebar)
          .contextMenu(forSelectionType: String.self) { selectedIDs in
            if let section = contextMenuGroupSection(forSelection: selectedIDs),
               let group = section.groupValue {
              Button("Set Icon…") {
                prepareGroupIconEdit(group)
              }

              if library.groupIcon(for: group, scopeKey: libraryScopeKey) != nil {
                Button("Remove Icon") {
                  library.setGroupIcon("", for: group, scopeKey: libraryScopeKey)
                }
              }

              Divider()

              Button("Connect All in App (\(connectableNodes(in: section).count))") {
                connectableNodes(in: section).forEach { openNodeInApp(node: $0) }
              }
              .disabled(connectableNodes(in: section).isEmpty)

              Button("Open All Externally (\(connectableNodes(in: section).count))") {
                connectableNodes(in: section).forEach { openNodeExternally($0) }
              }
              .disabled(connectableNodes(in: section).isEmpty)

              Button("Run Command on Group (\(connectableNodes(in: section).count))…") {
                presentRunCommand(preselecting: connectableNodes(in: section))
              }
              .disabled(connectableNodes(in: section).isEmpty)
            } else if let node = node(forSelection: selectedIDs) {
              Button("Rename") {
                prepareNodeRename(selectedIDs)
              }

              Divider()

              Button("Connect in App") {
                connectSelectionToNewTab(selectedIDs)
              }
              .disabled(!canConnectSelection(selectedIDs))

              Button("Open Externally") {
                openSelectionExternally(selectedIDs)
              }
              .disabled(!canConnectSelection(selectedIDs))

              Button("Run Command…") {
                presentRunCommand(preselecting: [node])
              }
              .disabled(!canConnectSelection(selectedIDs))
            }
          } primaryAction: { selectedIDs in
            connectSelectionToNewTab(selectedIDs)
          }
        }
      }

      Divider()

      HStack {
        if let lastRefreshedAt = store.lastRefreshedAt {
          Text("Updated \(lastRefreshedAt.formatted(date: .omitted, time: .shortened))")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }

        Spacer()

        Button("Quit") {
          NSApplication.shared.terminate(nil)
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
    }
  }

  private var detail: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .top, spacing: 16) {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
              if let icon = detailNode.flatMap({ groupIcon(for: $0) }) {
                GroupIconView(icon: icon)
              }

              Text(detailTitle)
            }
              .font(.title2.weight(.semibold))

            Text(detailSubtitle)
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }

          Spacer()

          if let connectionBadgeState = activeConnectionBadgeState {
            HStack(spacing: 10) {
              if connectionBadgeState == .connected {
                Button {
                  prepareUpload()
                } label: {
                  Label("Upload Files", systemImage: "arrow.up.to.line")
                }
                .help("Upload files")

                Button {
                  prepareDownload()
                } label: {
                  Label("Download File", systemImage: "arrow.down.to.line")
                }
                .help("Download file")
              }

              ConnectionStatusBadge(state: connectionBadgeState)
            }
          } else {
            HStack(spacing: 10) {
              Button("Connect") {
                if let actionNode {
                  openNodeInApp(node: actionNode)
                }
              }
              .buttonStyle(.borderedProminent)
              .disabled(actionNode == nil || actionLogin == nil)

              Button(openExternallyTitle) {
                if let actionNode {
                  openNodeExternally(actionNode)
                }
              }
              .disabled(actionNode == nil || actionLogin == nil)
            }
          }
        }

        if let detailNode {
          HStack(spacing: 8) {
            Text(detailNode.address)
              .font(.caption)
              .foregroundStyle(.secondary)

            if let detailLogin {
              Label(detailLogin, systemImage: "person.crop.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }

          ScrollView(.horizontal) {
            HStack(spacing: 6) {
              ForEach(detailNode.displayLabels(
                groupKey: settings.normalizedGroupingLabelKey,
                loginKey: settings.normalizedLoginLabelKey,
                limit: 8
              )) { label in
                DesktopLabelChip(label: label)
              }
            }
          }
          .scrollIndicators(.hidden)
        } else {
          Text("Select a server to start a Teleport session.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Text(activeTab?.terminalStore.statusMessage ?? "Ready to connect")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if let activeTab {
        EmbeddedTerminalView(
          sessionStore: activeTab.terminalStore,
          focusToken: terminalFocusToken,
          scrollbackLines: settings.terminalScrollbackLines,
          localEchoEnabled: settings.localEchoEnabled,
          fontFamily: settings.terminalFontFamily,
          fontSize: settings.terminalFontSize
        )
          .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .strokeBorder(.quaternary, lineWidth: 1)
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if store.isCheckingSession {
        VStack(spacing: 12) {
          ProgressView()
          Text("Checking Teleport session...")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if store.session.state != .active {
        ContentUnavailableView {
          Label("Teleport Login Required", systemImage: "person.badge.key")
        } description: {
          Text("Authenticate with Teleport to load your servers.")
        } actions: {
          Button("Login") {
            presentLoginSheet()
          }
          .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ContentUnavailableView(
          "No Active Connection",
          systemImage: "terminal",
          description: Text("Connect to a server from the sidebar to open a Teleport tab.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .padding(20)
  }

  private var selectedNodeBinding: Binding<String?> {
    Binding(
      get: {
        browserSelectedRowID
      },
      set: { newValue in
        browserSelectedRowID = newValue
        browserSelectedNodeID = newValue.flatMap(nodeID(fromRowID:))
      }
    )
  }

  private var statusLine: String {
    if store.isCheckingSession {
      return "Checking session..."
    }

    var components = [store.session.statusText]

    if let username = store.session.username {
      components.append("as \(username)")
    }

    if let validUntil = store.session.validUntil {
      components.append("until \(validUntil.formatted(date: .abbreviated, time: .shortened))")
    }

    if let proxy = store.session.proxy {
      components.append(proxy)
    }

    return components.joined(separator: " • ")
  }

  private var emptyStateText: String {
    if store.session.state == .expired {
      return "The current tsh session is expired. Run tsh login and wait for the desktop tab to refresh."
    }

    if store.session.state == .unavailable {
      return "Open Settings if you want to force a proxy, then run login."
    }

    if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "Try a different hostname, group or label value."
    }

    return "Teleport did not return any nodes for the current profile."
  }

  private var filteredNodes: [TeleportNode] {
    store.nodes.filter { node in
      guard node.matches(
        searchText: searchText,
        additionalText: library.name(for: node, scopeKey: libraryScopeKey)
      ) else {
        return false
      }

      if selectedGroup == Self.allGroups {
        return true
      }

      return node.groupValue(for: settings.normalizedGroupingLabelKey) == selectedGroup
    }
  }

  private var libraryScopeKey: String {
    library.scopeKey(session: store.session, settings: settings)
  }

  private var groupValues: [String] {
    guard let groupingKey = settings.normalizedGroupingLabelKey else {
      return []
    }

    return Array(Set(store.nodes.map { $0.groupValue(for: groupingKey) }))
      .sorted { lhs, rhs in
        lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
      }
  }

  private var favoriteNodes: [TeleportNode] {
    filteredNodes
      .filter { library.isFavorite(nodeID: $0.id, scopeKey: libraryScopeKey) }
      .sorted { lhs, rhs in
        library.name(for: lhs, scopeKey: libraryScopeKey).localizedCaseInsensitiveCompare(
          library.name(for: rhs, scopeKey: libraryScopeKey)
        ) == .orderedAscending
      }
  }

  private var recentNodes: [TeleportNode] {
    guard settings.showsRecentServers else {
      return []
    }

    let nodesByID = Dictionary(uniqueKeysWithValues: filteredNodes.map { ($0.id, $0) })
    let favoriteNodeIDs = Set(favoriteNodes.map(\.id))

    return library.recentNodeIDs(scopeKey: libraryScopeKey).compactMap { nodeID in
      guard !favoriteNodeIDs.contains(nodeID) else {
        return nil
      }

      return nodesByID[nodeID]
    }
  }

  private var sections: [DesktopServerSection] {
    var visibleSections: [DesktopServerSection] = []

    if !favoriteNodes.isEmpty {
      visibleSections.append(
        DesktopServerSection(id: "favorites", title: "Favorites", nodes: favoriteNodes)
      )
    }

    if !recentNodes.isEmpty {
      visibleSections.append(
        DesktopServerSection(id: "recent", title: "Recent", nodes: recentNodes)
      )
    }

    guard let groupingKey = settings.normalizedGroupingLabelKey else {
      if !filteredNodes.isEmpty {
        visibleSections.append(
          DesktopServerSection(id: "servers", title: "Servers", nodes: filteredNodes)
        )
      }
      return visibleSections
    }

    let grouped = Dictionary(grouping: filteredNodes) { node in
      node.groupValue(for: groupingKey)
    }

    visibleSections.append(
      contentsOf: grouped.keys
        .sorted { lhs, rhs in
          lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
        .map { key in
          DesktopServerSection(
            id: "group:\(key)",
            title: key,
            nodes: grouped[key, default: []],
            groupValue: key
          )
        }
    )

    return visibleSections
  }

  private func sectionIsExpandedBinding(for sectionID: String) -> Binding<Bool> {
    Binding(
      get: { !collapsedSectionIDs.contains(sectionID) },
      set: { isExpanded in
        withAnimation(.easeInOut(duration: 0.2)) {
          if isExpanded {
            collapsedSectionIDs.remove(sectionID)
          } else {
            collapsedSectionIDs.insert(sectionID)
          }
        }
      }
    )
  }

  private func toggleSection(_ sectionID: String) {
    withAnimation(.easeInOut(duration: 0.2)) {
      if collapsedSectionIDs.contains(sectionID) {
        collapsedSectionIDs.remove(sectionID)
      } else {
        collapsedSectionIDs.insert(sectionID)
      }
    }
  }

  private var areAllSectionsCollapsed: Bool {
    let sectionIDs = sections.map(\.id)
    return !sectionIDs.isEmpty && sectionIDs.allSatisfy { collapsedSectionIDs.contains($0) }
  }

  /// Collapses every visible section, or expands them all when they are already collapsed.
  private func toggleAllSections() {
    let sectionIDs = Set(sections.map(\.id))
    withAnimation(.easeInOut(duration: 0.2)) {
      if areAllSectionsCollapsed {
        collapsedSectionIDs.subtract(sectionIDs)
      } else {
        collapsedSectionIDs.formUnion(sectionIDs)
      }
    }
  }

  private var activeTab: DesktopTab? {
    tabStore.selectedTab
  }

  private var sidebarSelectedNode: TeleportNode? {
    guard let browserSelectedNodeID else {
      return nil
    }

    return store.nodes.first { $0.id == browserSelectedNodeID }
  }

  private var activeTabNode: TeleportNode? {
    guard let activeTab else {
      return nil
    }

    let nodeID = activeTab.terminalStore.connectedNodeID ?? activeTab.selectedNodeID

    guard let nodeID else {
      return nil
    }

    return store.nodes.first { $0.id == nodeID }
  }

  /// A tab without a node (local shell) must not borrow the sidebar's selection.
  private var detailNode: TeleportNode? {
    activeTab == nil ? sidebarSelectedNode : activeTabNode
  }

  private var detailLogin: String? {
    guard let detailNode else {
      return nil
    }

    return resolvedLogin(for: detailNode)
  }

  private var actionNode: TeleportNode? {
    detailNode
  }

  private var actionLogin: String? {
    guard let actionNode else {
      return nil
    }

    return resolvedLogin(for: actionNode)
  }

  private var activeConnectionBadgeState: TerminalConnectionState? {
    guard let activeTab else {
      return nil
    }

    switch activeTab.terminalStore.connectionState {
    case .connecting, .connected:
      return activeTab.terminalStore.connectionState
    case .idle, .disconnected:
      return nil
    }
  }

  private var detailTitle: String {
    if let detailNode {
      return library.name(for: detailNode, scopeKey: libraryScopeKey)
    }

    return activeTab?.displayTitle ?? "Select a Server"
  }

  private var detailSubtitle: String {
    if let detailNode, let groupingKey = settings.normalizedGroupingLabelKey {
      let groupValue = detailNode.groupValue(for: groupingKey)

      if groupValue != "Ungrouped" {
        return groupValue
      }
    }

    return statusLine
  }

  private var openExternallyTitle: String {
    let terminalApplication = settings.selectedTerminalApplication

    if terminalApplication == .systemDefault {
      return "Open Externally"
    }

    return "Open in \(terminalApplication.displayName)"
  }

  private func groupIcon(for node: TeleportNode) -> String? {
    guard let groupingKey = settings.normalizedGroupingLabelKey else {
      return nil
    }

    return library.groupIcon(for: node.groupValue(for: groupingKey), scopeKey: libraryScopeKey)
  }

  private func groupIcon(forNodeID nodeID: String?) -> String? {
    guard let nodeID, let node = store.nodes.first(where: { $0.id == nodeID }) else {
      return nil
    }

    return groupIcon(for: node)
  }

  private func resolvedLogin(for node: TeleportNode) -> String? {
    node.preferredLogin(
      labelKey: settings.normalizedLoginLabelKey,
      fallback: settings.normalizedFallbackLogin,
      allowedLogins: store.session.logins
    )
  }

  private func openNodeInApp(node: TeleportNode) {
    guard let command = store.connectCommand(for: node, settings: settings) else {
      store.errorMessage = "Could not resolve an SSH login for \(node.hostname)."
      SoundFeedbackService.play(.error, settings: settings)
      return
    }

    browserSelectedNodeID = node.id

    let login = resolvedLogin(for: node) ?? "unknown"
    let scopeKey = libraryScopeKey
    let tab = tabStore.openTab(
      windowState: DesktopWindowState.command(
        command,
        title: "\(login)@\(library.name(for: node, scopeKey: libraryScopeKey))",
        summary: "Running tsh ssh as \(login)",
        selectedNodeID: node.id,
        connectedNodeID: node.id
      )
    )
    tab.terminalStore.onConnectionEstablished = { [library] in
      library.recordRecent(nodeID: node.id, scopeKey: scopeKey)
      SoundFeedbackService.play(.connected, settings: settings)
    }
    SoundFeedbackService.play(.action, settings: settings)
    requestTerminalFocus()
  }

  private var commandTargets: [CommandTarget] {
    store.nodes.compactMap { node in
      resolvedLogin(for: node).map {
        CommandTarget(
          node: node,
          name: library.name(for: node, scopeKey: libraryScopeKey),
          login: $0,
          icon: groupIcon(for: node)
        )
      }
    }
    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// A run in progress keeps its own picks; otherwise the entry point (group, server) decides them.
  private func presentRunCommand(preselecting nodes: [TeleportNode]? = nil) {
    if let nodes, !commandStore.isRunning {
      commandTargetIDs = Set(nodes.map(\.id))
    }

    isRunCommandPresented = true
  }

  private func presentLoginSheet() {
    SoundFeedbackService.play(.action, settings: settings)
    isLoginSheetPresented = true
  }

  private func loginSheetDismissed() {
    reconcileSelection()
    requestTerminalFocus()
  }

  private func connectSelectionToNewTab(_ selectedIDs: Set<String>) {
    guard let node = node(forSelection: selectedIDs) else {
      return
    }

    openNodeInApp(node: node)
  }

  private func openSelectionExternally(_ selectedIDs: Set<String>) {
    guard let node = node(forSelection: selectedIDs) else {
      return
    }

    openNodeExternally(node)
  }

  private func canConnectSelection(_ selectedIDs: Set<String>) -> Bool {
    guard let node = node(forSelection: selectedIDs) else {
      return false
    }

    return resolvedLogin(for: node) != nil
  }

  private func node(forSelection selectedIDs: Set<String>) -> TeleportNode? {
    guard let rowID = selectedIDs.first,
          let nodeID = nodeID(fromRowID: rowID) else {
      return nil
    }

    return filteredNodes.first { $0.id == nodeID }
  }

  /// Right-clicking a section header reports the section ID (or nothing) instead of a row ID,
  /// so fall back to the header under the pointer.
  private func contextMenuGroupSection(forSelection selectedIDs: Set<String>) -> DesktopServerSection? {
    guard node(forSelection: selectedIDs) == nil else {
      return nil
    }

    let groupSections = sections.filter { $0.groupValue != nil }
    return groupSections.first { selectedIDs.contains($0.id) }
      ?? groupSections.first { $0.groupValue == hoveredHeaderGroup }
  }

  private func connectableNodes(in section: DesktopServerSection) -> [TeleportNode] {
    section.nodes.filter { resolvedLogin(for: $0) != nil }
  }

  private func openNodeExternally(_ node: TeleportNode) {
    store.connect(to: node, settings: settings)
  }

  private func toggleFavorite(for node: TeleportNode) {
    library.toggleFavorite(nodeID: node.id, scopeKey: libraryScopeKey)
    SoundFeedbackService.play(.favorite, settings: settings)
  }

  private func rowID(sectionID: String, nodeID: String) -> String {
    "\(sectionID)\u{1F}\(nodeID)"
  }

  private func nodeID(fromRowID rowID: String) -> String? {
    rowID.split(separator: "\u{1F}", maxSplits: 1).last.map(String.init)
  }

  private func preferredRowID(for nodeID: String) -> String? {
    guard let section = sections.last(where: { section in
      section.nodes.contains { $0.id == nodeID }
    }) else {
      return nil
    }

    return rowID(sectionID: section.id, nodeID: nodeID)
  }

  private var renameAlertIsPresented: Binding<Bool> {
    Binding(
      get: { renamedNodeID != nil },
      set: { isPresented in
        if !isPresented {
          renamedNodeID = nil
        }
      }
    )
  }

  private var groupIconAlertIsPresented: Binding<Bool> {
    Binding(
      get: { editedGroupIconGroup != nil },
      set: { isPresented in
        if !isPresented {
          editedGroupIconGroup = nil
        }
      }
    )
  }

  private func prepareGroupIconEdit(_ group: String) {
    editedGroupIconGroup = group
    editedGroupIcon = library.groupIcon(for: group, scopeKey: libraryScopeKey) ?? ""
  }

  private func applyGroupIconEdit() {
    guard let editedGroupIconGroup else {
      return
    }

    library.setGroupIcon(editedGroupIcon, for: editedGroupIconGroup, scopeKey: libraryScopeKey)
    self.editedGroupIconGroup = nil
  }

  private func prepareNodeRename(_ selectedIDs: Set<String>) {
    guard let node = node(forSelection: selectedIDs) else {
      return
    }

    renamedNodeID = node.id
    renamedNodeName = library.name(for: node, scopeKey: libraryScopeKey)
    isRenameFieldFocused = true
  }

  private func applyNodeRename() {
    guard let renamedNodeID else {
      return
    }

    library.rename(nodeID: renamedNodeID, to: renamedNodeName, scopeKey: libraryScopeKey)
    isRenameFieldFocused = false
    self.renamedNodeID = nil
  }

  private func reconcileSelection() {
    if let activeTab {
      // A local shell has no node and must stay that way.
      guard let selectedNodeID = activeTab.selectedNodeID,
            !store.nodes.contains(where: { $0.id == selectedNodeID }) else {
        return
      }

      guard !filteredNodes.isEmpty else {
        activeTab.selectedNodeID = nil
        return
      }

      activeTab.selectedNodeID = filteredNodes[0].id
      return
    }

    if let browserSelectedNodeID,
       store.nodes.contains(where: { $0.id == browserSelectedNodeID }) {
      if browserSelectedRowID.flatMap(nodeID(fromRowID:)) != browserSelectedNodeID {
        browserSelectedRowID = preferredRowID(for: browserSelectedNodeID)
      }
      return
    }

    guard !filteredNodes.isEmpty else {
      browserSelectedNodeID = nil
      browserSelectedRowID = nil
      return
    }

    browserSelectedNodeID = filteredNodes[0].id
    browserSelectedRowID = preferredRowID(for: filteredNodes[0].id)
  }

  private func syncSidebarSelectionToActiveTab() {
    guard let selectedNodeID = activeTab?.selectedNodeID else {
      return
    }

    browserSelectedNodeID = selectedNodeID
    browserSelectedRowID = preferredRowID(for: selectedNodeID)
  }

  private func closeTab(_ tab: DesktopTab) {
    browserSelectedNodeID = tab.selectedNodeID
    browserSelectedRowID = tab.selectedNodeID.flatMap(preferredRowID(for:))
    _ = tabStore.closeTab(id: tab.id)
    SoundFeedbackService.play(.dismissed, settings: settings)
  }

  /// Returns false when the action does not apply right now, so the key falls through to the system.
  private func performShortcut(_ action: DesktopAction) -> Bool {
    guard isAvailable(action) else {
      return false
    }

    switch action {
    case .commandPalette:
      toggleCommandPalette()
    case .refreshServers:
      Task {
        await store.refresh(using: settings, forceRefresh: true)
        reconcileSelection()
      }
    case .login:
      presentLoginSheet()
    case .collapseGroups:
      toggleAllSections()
    case .toggleServers:
      columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
    case .find:
      showTerminalSearch()
    case .findNext:
      findNextSearchResult()
    case .findPrevious:
      findPreviousSearchResult()
    case .newTab:
      toggleCommandPalette(newTabPicker: true)
    case .closeTab:
      if let activeTab {
        closeTab(activeTab)
      }
    case .previousTab:
      tabStore.selectPreviousTab()
    case .nextTab:
      tabStore.selectNextTab()
    case .moveTabLeft:
      _ = withAnimation(.snappy(duration: 0.25)) { tabStore.moveSelectedTab(by: -1) }
    case .moveTabRight:
      _ = withAnimation(.snappy(duration: 0.25)) { tabStore.moveSelectedTab(by: 1) }
    case .uploadFiles:
      prepareUpload()
    case .downloadFile:
      prepareDownload()
    case .runCommand:
      presentRunCommand()
    }

    return true
  }

  private func isAvailable(_ action: DesktopAction) -> Bool {
    switch action {
    case .commandPalette, .newTab, .refreshServers, .login, .collapseGroups, .toggleServers, .runCommand:
      return true
    case .find, .findNext, .findPrevious, .closeTab, .previousTab, .nextTab, .moveTabLeft, .moveTabRight:
      return activeTab != nil
    case .uploadFiles, .downloadFile:
      return activeConnectionBadgeState == .connected
    }
  }

  /// Shows the ⌘N hints per the setting; the delayed mode keeps quick shortcuts like ⌘C from flashing them.
  private func setCommandHeld(_ isHeld: Bool) {
    guard isHeld, settings.tabShortcutHints != .off else {
      commandHoldTask?.cancel()
      commandHoldTask = nil
      isCommandHeld = false
      return
    }

    guard commandHoldTask == nil else { return }
    if settings.tabShortcutHints == .immediately {
      isCommandHeld = true
      commandHoldTask = Task {}
      return
    }

    commandHoldTask = Task {
      try? await Task.sleep(for: .milliseconds(700))
      guard !Task.isCancelled else { return }
      isCommandHeld = true
    }
  }

  /// Slot the dragged tab is over, and how far it travels to sit there (signed, in points).
  /// Passing a neighbour's midpoint claims that neighbour's slot.
  private func dragSlot() -> (index: Int, distance: CGFloat)? {
    let tabs = tabStore.tabs
    guard let draggedTabID, let from = tabs.firstIndex(where: { $0.id == draggedTabID }) else { return nil }
    let direction = dragOffset > 0 ? 1 : -1
    var index = from
    var distance: CGFloat = 0
    while tabs.indices.contains(index + direction),
          let width = tabWidths[tabs[index + direction].id],
          abs(dragOffset) > abs(distance) + (width + Self.tabSpacing) / 2 {
      distance += (width + Self.tabSpacing) * CGFloat(direction)
      index += direction
    }
    return (index, distance)
  }

  /// Tabs between the dragged tab's origin and its target slot slide one tab-width out of the way.
  private func neighbourShift(forTabAt index: Int) -> CGFloat {
    guard let draggedTabID, let dragTarget,
          let from = tabStore.tabs.firstIndex(where: { $0.id == draggedTabID }),
          let width = tabWidths[draggedTabID] else { return 0 }
    let step = width + Self.tabSpacing
    if dragTarget > from, index > from, index <= dragTarget { return -step }
    if dragTarget < from, index < from, index >= dragTarget { return step }
    return 0
  }

  /// The tab follows the cursor while neighbours slide aside; the array is only reordered once it has settled.
  private func reorderGesture(for tab: DesktopTab) -> some Gesture {
    DragGesture(minimumDistance: 5, coordinateSpace: .named(Self.tabStripSpace))
      .onChanged { value in
        guard !isSettling else { return }
        if draggedTabID == nil {
          dragTarget = tabStore.tabs.firstIndex { $0.id == tab.id }
          withAnimation(.snappy(duration: 0.15)) { draggedTabID = tab.id }
        }
        dragOffset = value.translation.width

        if let slot = dragSlot(), slot.index != dragTarget {
          withAnimation(.snappy(duration: 0.22)) { dragTarget = slot.index }
        }
      }
      .onEnded { _ in
        guard !isSettling, let id = draggedTabID, let slot = dragSlot() else { return }
        let targetID = tabStore.tabs[slot.index].id

        withAnimation(.snappy(duration: 0.2), completionCriteria: .logicallyComplete) {
          isSettling = true
          dragOffset = slot.distance
        } completion: {
          // Every offset now equals the final layout, so swapping the order is invisible.
          var transaction = Transaction()
          transaction.disablesAnimations = true
          withTransaction(transaction) {
            tabStore.moveTab(id: id, onto: targetID)
            draggedTabID = nil
            dragTarget = nil
            dragOffset = 0
            isSettling = false
          }
        }
      }
  }

  private func toggleCommandPalette(newTabPicker: Bool = false) {
    if isCommandPalettePresented {
      dismissCommandPalette()
    } else {
      isNewTabPicker = newTabPicker
      isCommandPalettePresented = true
    }
  }

  private func dismissCommandPalette() {
    isCommandPalettePresented = false
    isNewTabPicker = false
    requestTerminalFocus()
  }

  /// ⌘T: a local shell first, then the servers connected most recently.
  private var newTabItems: [CommandPaletteItem] {
    let nodesByID = Dictionary(store.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let recents = library.recentNodeIDs(scopeKey: libraryScopeKey)
      .compactMap { nodesByID[$0] }
      .filter { resolvedLogin(for: $0) != nil }
      .map { node in
        CommandPaletteItem(
          id: "host-\(node.id)",
          title: library.name(for: node, scopeKey: libraryScopeKey),
          subtitle: node.address,
          icon: groupIcon(for: node) ?? "server.rack"
        ) {
          openNodeInApp(node: node)
        }
      }

    let local = CommandPaletteItem(id: "local-shell", title: "Local Terminal", subtitle: nil, icon: "terminal") {
      tabStore.openTab(windowState: .shell())
      SoundFeedbackService.play(.action, settings: settings)
      requestTerminalFocus()
    }

    return [local] + recents
  }

  private var commandPaletteItems: [CommandPaletteItem] {
    if isNewTabPicker {
      return newTabItems
    }

    let actionItems = DesktopAction.allCases
      .filter { $0 != .commandPalette && isAvailable($0) }
      .map { action in
        CommandPaletteItem(
          id: action.rawValue,
          title: action.title,
          subtitle: shortcuts.shortcut(for: action)?.label,
          icon: action.systemImage
        ) {
          _ = performShortcut(action)
        }
      }

    let hostItems = store.nodes
      .filter { resolvedLogin(for: $0) != nil }
      .sorted { library.name(for: $0, scopeKey: libraryScopeKey) < library.name(for: $1, scopeKey: libraryScopeKey) }
      .map { node in
        CommandPaletteItem(
          id: "host-\(node.id)",
          title: library.name(for: node, scopeKey: libraryScopeKey),
          subtitle: node.address,
          icon: groupIcon(for: node) ?? "server.rack"
        ) {
          openNodeInApp(node: node)
        }
      }

    return actionItems + hostItems
  }

  private func requestTerminalFocus() {
    terminalFocusToken += 1
  }

  private func showTerminalSearch() {
    activeTab?.terminalStore.showSearch()
  }

  private func findNextSearchResult() {
    activeTab?.terminalStore.findNext()
  }

  private func findPreviousSearchResult() {
    activeTab?.terminalStore.findPrevious()
  }

  private func prepareUpload() {
    remoteFilePath = "~/"
    uploadURLs = []
    resetFileProgress()
    fileTransferMessage = nil
    fileTransferDirection = .upload
  }

  private func prepareDownload() {
    remoteFilePath = "~/"
    resetFileProgress()
    fileTransferMessage = nil
    fileTransferProgress = nil
    fileTransferDirection = .download
  }

  private func chooseUploadFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.canChooseFiles = true

    guard panel.runModal() == .OK else {
      return
    }

    addUploadURLs(panel.urls)
  }

  private func addUploadURLs(_ urls: [URL]) {
    // scp without -r cannot send directories, so folders are skipped.
    let files = urls.filter {
      $0.isFileURL && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
    }

    uploadURLs += files.filter { !uploadURLs.contains($0) }
    resetFileProgress()
  }

  private func removeUploadURL(_ url: URL) {
    uploadURLs.removeAll { $0 == url }
    resetFileProgress()
  }

  private func resetFileProgress() {
    fileProgress = [:]
    fileErrors = [:]
    fileTransferProgress = nil
    fileTransferMessage = nil
  }

  /// Per-file updates arrive from several `tsh scp` processes; the overall bar is their mean.
  private func applyTransferUpdate(
    _ index: Int,
    _ update: TeleportFileTransferOperation.Update,
    count: Int
  ) {
    switch update {
    case .progress(let progress):
      fileProgress[index] = progress
    case .failed(let message):
      fileErrors[index] = message
    }

    fileTransferProgress = fileProgress.values.reduce(0, +) / Double(max(count, 1))
  }

  private func uploadFiles() {
    guard !uploadURLs.isEmpty,
          let transferTarget else {
      return
    }

    let urls = uploadURLs
    let remotePath = remoteFilePath
    resetFileProgress()
    isTransferringFile = true
    fileTransferProgress = 0
    fileTransferMessage = "Uploading \(urls.count) file\(urls.count == 1 ? "" : "s")…"

    Task {
      do {
        let operation = try TeleportFileTransferService().uploadOperation(
          localURLs: urls,
          remotePath: remotePath,
          login: transferTarget.login,
          hostname: transferTarget.hostname
        )
        fileTransferOperation = operation
        try await operation.run { index, update in
          Task { @MainActor in
            applyTransferUpdate(index, update, count: urls.count)
          }
        }
        fileTransferDirection = nil
        showFileTransferToast("Upload complete")
        SoundFeedbackService.play(.completed, settings: settings)
      } catch {
        fileTransferMessage = error.localizedDescription
        SoundFeedbackService.play(.error, settings: settings)
      }

      isTransferringFile = false
      fileTransferOperation = nil
    }
  }

  private func downloadFile() {
    guard let transferTarget else {
      return
    }

    let panel = NSOpenPanel()
    panel.prompt = "Download Here"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true

    guard panel.runModal() == .OK,
          let localDirectoryURL = panel.url else {
      return
    }

    let remotePath = remoteFilePath
    resetFileProgress()
    isTransferringFile = true
    fileTransferProgress = 0
    fileTransferMessage = "Downloading file…"

    Task {
      do {
        let operation = try TeleportFileTransferService().downloadOperation(
          remotePath: remotePath,
          localDirectoryURL: localDirectoryURL,
          login: transferTarget.login,
          hostname: transferTarget.hostname
        )
        fileTransferOperation = operation
        try await operation.run { index, update in
          Task { @MainActor in
            applyTransferUpdate(index, update, count: 1)
          }
        }
        fileTransferDirection = nil
        showFileTransferToast("Download complete")
        SoundFeedbackService.play(.completed, settings: settings)
      } catch {
        fileTransferMessage = error.localizedDescription
        SoundFeedbackService.play(.error, settings: settings)
      }

      isTransferringFile = false
      fileTransferOperation = nil
    }
  }

  private func cancelFileTransfer() {
    fileTransferMessage = "Cancelling transfer…"
    fileTransferOperation?.cancel()
  }

  private var transferTarget: (login: String, hostname: String)? {
    guard activeConnectionBadgeState == .connected,
          let node = activeTabNode,
          let login = resolvedLogin(for: node) else {
      return nil
    }

    return (login, node.hostname)
  }

  private func showFileTransferToast(_ message: String) {
    fileTransferToastMessage = message

    Task {
      try? await Task.sleep(for: .seconds(3))

      if fileTransferToastMessage == message {
        fileTransferToastMessage = nil
      }
    }
  }
}

private enum FileTransferDirection: String, Identifiable {
  case upload
  case download

  var id: String {
    rawValue
  }
}

private struct FileTransferView: View {
  let direction: FileTransferDirection
  @Binding var remotePath: String
  let uploadURLs: [URL]
  let isTransferring: Bool
  let message: String?
  let progress: Double?
  let fileProgress: [Int: Double]
  let fileErrors: [Int: String]
  let onCancel: () -> Void
  let onChooseFiles: () -> Void
  let onDropFiles: ([URL]) -> Void
  let onRemoveFile: (URL) -> Void
  let onChooseDownloadDirectory: () -> Void
  let onUpload: () -> Void

  @State private var isDropTargeted = false

  var body: some View {
    VStack(spacing: 18) {
      Text(direction == .upload ? "Upload Files" : "Download File")
        .font(.headline)

      TextField(
        direction == .upload ? "Upload destination" : "Remote file path",
        text: $remotePath
      )
      .textFieldStyle(.roundedBorder)
      .disabled(isTransferring)

      if direction == .upload {
        Button(action: onChooseFiles) {
          VStack(spacing: 8) {
            Image(systemName: "doc.badge.plus")
              .font(.title2)

            Text(uploadButtonTitle)

            Text("or drop files here")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, minHeight: 90)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(isDropTargeted ? 0.8 : 0.35))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: isDropTargeted ? 2 : 0)
        }
        .disabled(isTransferring)

        if !uploadURLs.isEmpty {
          fileList
        }

        Button("Upload", action: onUpload)
          .buttonStyle(.borderedProminent)
          .disabled(uploadURLs.isEmpty || remotePathIsEmpty || isTransferring)
      } else {
        Button("Choose Destination and Download", action: onChooseDownloadDirectory)
          .buttonStyle(.borderedProminent)
          .disabled(remotePathIsEmpty || isTransferring)
      }

      if isTransferring {
        VStack(spacing: 10) {
          if let progress {
            // Per-file bars are in the list above; downloads have no list.
            if direction == .download {
              ProgressView(value: progress)
            }

            Text("\(Int(progress * 100))%")
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          } else {
            ProgressView()
          }

          if let message {
            Text(message)
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          Button("Cancel", role: .destructive, action: onCancel)
        }
        .frame(maxWidth: .infinity)
      }

      if let message, !isTransferring {
        Text(message)
          .font(.caption)
          .foregroundStyle(.red)
          .multilineTextAlignment(.center)
      }
    }
    .padding(20)
    .frame(width: 420)
    .interactiveDismissDisabled(isTransferring)
    .dropDestination(for: URL.self) { urls, _ in
      guard direction == .upload, !isTransferring else {
        return false
      }

      onDropFiles(urls)
      return true
    } isTargeted: {
      isDropTargeted = $0 && direction == .upload && !isTransferring
    }
  }

  private var fileList: some View {
    ScrollView {
      VStack(spacing: 8) {
        ForEach(Array(uploadURLs.enumerated()), id: \.element) { index, url in
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              Text(url.lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)

              Spacer()

              if fileErrors[index] != nil {
                Image(systemName: "exclamationmark.circle.fill")
                  .foregroundStyle(.red)
              } else if fileProgress[index] == 1 {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(.green)
              } else if !isTransferring {
                Button {
                  onRemoveFile(url)
                } label: {
                  Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove")
              }
            }

            if let error = fileErrors[index] {
              Text(error)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
            } else if isTransferring || fileProgress[index] != nil {
              ProgressView(value: fileProgress[index] ?? 0)
            }
          }
        }
      }
    }
    .frame(maxHeight: 180)
  }

  private var uploadButtonTitle: String {
    if uploadURLs.isEmpty {
      return "Choose Files…"
    }

    return "\(uploadURLs.count) file\(uploadURLs.count == 1 ? "" : "s") selected · Add more…"
  }

  private var remotePathIsEmpty: Bool {
    remotePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

private struct FileTransferToast: View {
  let message: String

  var body: some View {
    Label(message, systemImage: "checkmark.circle.fill")
      .font(.callout.weight(.medium))
      .foregroundStyle(.white)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(.green, in: Capsule())
      .shadow(radius: 8, y: 3)
  }
}

private struct DesktopServerSection: Identifiable {
  let id: String
  let title: String
  let nodes: [TeleportNode]
  var groupValue: String? = nil
}

private struct ConnectionStatusBadge: View {
  let state: TerminalConnectionState

  var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(indicatorColor)
        .frame(width: 8, height: 8)

      Text(labelText)
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(
      Capsule()
        .fill(.quaternary.opacity(0.35))
    )
  }

  private var labelText: String {
    switch state {
    case .connecting:
      return "Connecting"
    case .connected:
      return "Connected"
    case .idle, .disconnected:
      return ""
    }
  }

  private var indicatorColor: Color {
    switch state {
    case .connecting:
      return .yellow
    case .connected:
      return .green
    case .idle, .disconnected:
      return .secondary
    }
  }
}

private struct DesktopTabPillView: View {
  let title: String
  let icon: String?
  let isSelected: Bool
  let size: TabSize
  /// Shown as ⌘N in place of the close button while ⌘ is held.
  let shortcutNumber: Int?
  let onSelect: () -> Void
  let onClose: () -> Void

  @State private var isHovered = false

  var body: some View {
    HStack(spacing: 6) {
      // Taps instead of Buttons: on macOS a Button swallows the mouse drag, so tabs could not be reordered.
      HStack(spacing: 8) {
        Group {
          if let icon {
            GroupIconView(icon: icon)
          } else {
            Image(systemName: "terminal")
          }
        }
          .font(.caption)
          .foregroundStyle(isSelected ? .primary : .secondary)

        Text(title)
          .font(size.font.weight(.medium))
          .lineLimit(1)
          .foregroundStyle(isSelected ? .primary : .secondary)
      }
      .padding(.leading, 10)
      .padding(.vertical, size.verticalPadding)
      .contentShape(Rectangle())
      .onTapGesture(perform: onSelect)
      .accessibilityAddTraits(.isButton)

      if let shortcutNumber {
        Text("⌘\(shortcutNumber)")
          .font(.caption2.weight(.semibold).monospacedDigit())
          .foregroundStyle(.secondary)
          .padding(.vertical, 6)
          .padding(.trailing, 10)
          .transition(.opacity)
      } else {
        Image(systemName: "xmark")
          .font(.caption2.weight(.bold))
          .foregroundStyle(.secondary)
          .padding(6)
          .contentShape(Circle())
          .onTapGesture(perform: onClose)
          .accessibilityLabel("Close Tab")
          .accessibilityAddTraits(.isButton)
          .padding(.trailing, 6)
          .transition(.opacity)
      }
    }
    .background(
      Capsule()
        .fill(Color.primary.opacity(isSelected ? 0.07 : isHovered ? 0.04 : 0))
    )
    .overlay(
      Capsule()
        .strokeBorder(Color.primary.opacity(isSelected ? 0.12 : 0), lineWidth: 1)
    )
    .overlay {
      MiddleClickView(action: onClose)
    }
    .onHover { isHovered = $0 }
    .animation(.easeOut(duration: 0.15), value: isHovered)
    .animation(.snappy(duration: 0.2), value: isSelected)
    .animation(.easeOut(duration: 0.15), value: shortcutNumber)
  }
}

/// Only claims the middle button, so left and right clicks still reach the SwiftUI buttons.
private struct MiddleClickView: NSViewRepresentable {
  let action: () -> Void

  func makeNSView(context: Context) -> MiddleClickNSView {
    MiddleClickNSView()
  }

  func updateNSView(_ nsView: MiddleClickNSView, context: Context) {
    nsView.action = action
  }
}

private final class MiddleClickNSView: NSView {
  var action: (() -> Void)?

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let event = NSApp.currentEvent,
          event.type == .otherMouseDown || event.type == .otherMouseUp,
          event.buttonNumber == 2 else {
      return nil
    }

    return super.hitTest(point)
  }

  override func otherMouseUp(with event: NSEvent) {
    guard event.buttonNumber == 2 else {
      super.otherMouseUp(with: event)
      return
    }

    action?()
  }
}

private struct DesktopLabelChip: View {
  let label: TeleportLabel

  var body: some View {
    Text("\(label.key): \(label.value)")
      .font(.caption2)
      .lineLimit(1)
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(
        Capsule(style: .continuous)
          .fill(.quaternary.opacity(0.5))
      )
  }
}
