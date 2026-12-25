import AppKit
import SwiftUI

private let noteGold = Color(red: 0.937, green: 0.710, blue: 0.427)
private let noteText = Color(red: 0.961, green: 0.961, blue: 0.969)
private let noteMuted = Color(red: 0.659, green: 0.706, blue: 0.776)
private let noteCard = Color(red: 0.082, green: 0.102, blue: 0.129)
private let noteLine = Color(red: 0.157, green: 0.188, blue: 0.224)
private let noteGreen = Color(red: 0.47, green: 0.84, blue: 0.67)

/// A quick editor and an in-panel list, both backed by IslandDeck's persistent draft.
struct DeckNotesSection: View {
  @ObservedObject var deck: IslandDeck
  @Environment(\.deckCardMinHeight) private var viewportHeight
  @State private var checklist = false
  @State private var confirmDelete = false
  @State private var deleteDraft: DeckNoteDraft?
  @State private var deleteItem: DeckNoteItem?
  private var deleteTitle: String {
    let title = deleteItem?.title ?? deleteDraft?.content.title ?? ""
    return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "无标题" : title
  }
  @State private var confirmDiscard = false
  @State private var query = ""
  @FocusState private var focus: EditorFocus?
  private enum EditorFocus { case title, body, search }

  private var height: CGFloat { max(140, viewportHeight > 0 ? viewportHeight : 207) }
  private var readError: String? { deck.snapshot.notes.error }
  private var editorError: String? { readError ?? deck.noteActionError }

  var body: some View {
    Group {
      if deck.notesListVisible {
        listPage
      } else if let draft = deck.noteEditor {
        editorPage(draft)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          header
          Spacer(minLength: 0)
          Text(readError ?? "正在读取本地便签…")
            .font(.system(size: 11)).foregroundStyle(noteMuted)
          Spacer(minLength: 0)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .frame(height: height, alignment: .topLeading)
    .font(.system(size: 12))
    .foregroundStyle(noteText)
    .onAppear { deck.ensureNoteEditor() }
    .onChange(of: deck.snapshot.notes.loaded) { _, loaded in if loaded { deck.ensureNoteEditor() } }
    .onChange(of: deck.noteEditor?.id) { _, _ in checklist = false; focus = nil }
    .onChange(of: deck.noteFocusRequest) { _, _ in
      if !deck.notesListVisible {
        DispatchQueue.main.async { focus = .title }
      }
    }
    .onDisappear { deck.flushNoteEditor() }
    .confirmationDialog("删除「\(String(deleteTitle.prefix(80)))」？", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("删除这条便签", role: .destructive) {
        if let item = deleteItem { deck.deleteListedNote(confirmed: item) }
        else if let draft = deleteDraft { deck.deleteQuickNote(confirmed: draft) }
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("仅删除这条便签（包括未保存的更改），其他便签与固定事项不会改变。")
    }
    .confirmationDialog("放弃当前未保存的更改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
      Button("放弃更改", role: .destructive) { deck.discardNoteChanges() }
      Button("取消", role: .cancel) {}
    } message: {
      Text("当前草稿会替换为最新的本地记录；请先复制需要保留的文字。")
    }
  }

  private var header: some View {
    HStack(spacing: 8) {
      Text("快速便签").font(.system(size: 12, weight: .medium))
      Spacer(minLength: 4)
      action("所有便签", symbol: "list.bullet", tint: noteText, fill: noteCard) {
        focus = nil
        deck.openAllNotes()
      }
      action("新建", symbol: "plus", tint: noteGold, fill: noteGold.opacity(0.18)) {
        deck.newQuickNote()
      }.disabled(readError != nil || !deck.snapshot.notes.loaded)
    }
  }

  private func editorPage(_ draft: DeckNoteDraft) -> some View {
    let canEdit = draft.writable && readError == nil && !deck.noteDeletionPending
    return VStack(alignment: .leading, spacing: 6) {
      header
      HStack(alignment: .center, spacing: 8) {
        Group {
          if canEdit {
            TextField("无标题", text: Binding(
              get: { deck.noteEditor?.content.title ?? "" },
              set: deck.changeNoteTitle))
              .textFieldStyle(.plain)
              .focused($focus, equals: .title)
          } else {
            Text(draft.content.title.isEmpty ? "无标题" : draft.content.title).textSelection(.enabled)
          }
        }
        .font(.system(size: 18, weight: .bold))
        .lineLimit(1)
        .accessibilityLabel("便签标题")
        Spacer(minLength: 0)
        Text(noteDate(draft.updatedAt, editing: true))
          .font(.system(size: 9))
          .foregroundStyle(noteMuted)
          .lineLimit(1)
      }
      .frame(minHeight: 24)
      Rectangle().fill(noteLine).frame(height: 0.5)

      if let error = editorError {
        HStack(spacing: 4) {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          Text(error).font(.system(size: 10)).lineLimit(2)
          Spacer(minLength: 0)
          if readError == nil && deck.pendingNoteRequest == nil {
            Button("重试") { deck.retryNoteSave() }.buttonStyle(.plain).foregroundStyle(noteGold)
            Button("放弃") { confirmDiscard = true }.buttonStyle(.plain).foregroundStyle(noteMuted)
          }
        }.foregroundStyle(.orange)
      }

      Group {
        if checklist {
          checklistBody(draft, editable: canEdit)
        } else if !canEdit {
          ScrollView {
            Text(draft.content.body).textSelection(.enabled)
              .font(.system(size: 12, weight: .regular))
              .frame(maxWidth: .infinity, alignment: .topLeading)
          }.frame(minHeight: 35, maxHeight: .infinity)
        } else {
          ZStack(alignment: .topLeading) {
            TextEditor(text: Binding(
              get: { deck.noteEditor?.content.body ?? "" },
              set: deck.changeNoteBody))
              .font(.system(size: 12, weight: .regular))
              .foregroundColor(noteText)
              .scrollContentBackground(.hidden)
              .background(Color.clear)
              .scrollIndicators(.visible)
              .focused($focus, equals: .body)
              .disabled(!canEdit)
              .accessibilityLabel("便签正文")
            if draft.content.body.isEmpty {
              Text("继续输入…")
                .font(.system(size: 12))
                .foregroundStyle(noteMuted.opacity(0.83))
                .padding(.leading, 4).padding(.top, 3)
                .allowsHitTesting(false)
            }
          }
          .frame(minHeight: 35, maxHeight: .infinity)
        }
      }
      .openDashboardGlassGroup(padding: 4)
      toolbar(draft, canEdit: canEdit)
    }
  }

  private func toolbar(_ draft: DeckNoteDraft, canEdit: Bool) -> some View {
    HStack(spacing: 9) {
      toolbarButton("清单", symbol: checklist ? "checklist.checked" : "list.bullet",
                    tint: checklist ? noteGold : noteMuted) {
        checklist.toggle()
      }.help("在原正文中编辑可勾选事项，不丢失其他文字")
      toolbarButton("删除", symbol: "trash", tint: noteMuted) {
        deleteItem = nil
        deleteDraft = draft
        confirmDelete = true
      }.disabled(readError != nil || deck.pendingNoteRequest != nil || UUID(uuidString: draft.id) == nil ||
                 (!draft.hasText && draft.original == nil))
      Spacer(minLength: 2)
      if deck.pendingNoteRequest != nil {
        ProgressView().controlSize(.mini)
        Text("保存中").font(.system(size: 9)).foregroundStyle(noteMuted)
      } else if editorError != nil {
        Label("未保存", systemImage: "exclamationmark.circle")
          .font(.system(size: 9)).foregroundStyle(.orange)
      } else if draft.dirty {
        Label("待保存", systemImage: "clock")
          .font(.system(size: 9)).foregroundStyle(noteGold)
      } else if draft.original != nil {
        Label("已自动保存", systemImage: "checkmark")
          .font(.system(size: 9)).foregroundStyle(noteGreen)
      } else {
        Text("新便签").font(.system(size: 9)).foregroundStyle(noteMuted)
      }
      Text("\(draft.content.body.count) 字")
        .font(.system(size: 9)).monospacedDigit().foregroundStyle(noteMuted)
        .lineLimit(1)
        .accessibilityLabel("正文 \(draft.content.body.count) 字")
    }
    .padding(.horizontal, 9)
    .frame(minHeight: 27, maxHeight: 29)
    .background(noteCard, in: RoundedRectangle(cornerRadius: 9))
  }

  private func action(_ title: String, symbol: String, tint: Color, fill: Color,
                      perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Label(title, systemImage: symbol)
        .labelStyle(.titleAndIcon)
        .font(.system(size: 10, weight: .medium))
        .lineLimit(1)
        .padding(.horizontal, 9).frame(height: 21)
        .foregroundStyle(tint)
        .background(fill, in: Capsule())
    }.buttonStyle(.plain)
  }

  private func toolbarButton(_ title: String, symbol: String, tint: Color,
                             perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Label(title, systemImage: symbol)
        .font(.system(size: 10))
        .foregroundStyle(tint)
        .lineLimit(1)
    }.buttonStyle(.plain)
  }

  // Checklist is an editing mode of the same body; markdown markers are stored verbatim.
  // Ordinary lines (including blank lines) are not transformed when entering/leaving this mode.
  private func checklistBody(_ draft: DeckNoteDraft, editable: Bool) -> some View {
    let lines = draft.content.body.components(separatedBy: "\n")
    return ScrollView {
      VStack(alignment: .leading, spacing: 5) {
        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
          if let task = checklistLine(line) {
            HStack(spacing: 6) {
              Button {
                replaceLine(index, with: task.done ? "- [ ] " + task.text : "- [x] " + task.text)
              } label: {
                Image(systemName: task.done ? "checkmark.square.fill" : "square")
                  .foregroundStyle(task.done ? noteGreen : noteMuted)
              }.buttonStyle(.plain).disabled(!editable)
                .accessibilityLabel(task.done ? "标为未完成" : "标为完成")
              TextField("事项", text: Binding(get: {
                let current = deck.noteEditor?.content.body.components(separatedBy: "\n") ?? []
                guard current.indices.contains(index) else { return task.text }
                return checklistLine(current[index])?.text ?? task.text
              }, set: { text in
                let current = deck.noteEditor?.content.body.components(separatedBy: "\n") ?? []
                guard current.indices.contains(index), let value = checklistLine(current[index]) else { return }
                replaceLine(index, with: (value.done ? "- [x] " : "- [ ] ") + text)
              })).textFieldStyle(.plain)
                .strikethrough(task.done)
                .disabled(!editable)
                .foregroundStyle(task.done ? noteMuted : noteText)
            }
          } else if !line.isEmpty {
            Text(line).foregroundStyle(noteMuted).textSelection(.enabled)
          }
        }
        Button {
          let body = deck.noteEditor?.content.body ?? ""
          deck.changeNoteBody(body.isEmpty ? "- [ ] " : body + "\n- [ ] ")
        } label: {
          Label("添加事项", systemImage: "plus.circle")
            .font(.system(size: 11)).foregroundStyle(noteGold)
        }.buttonStyle(.plain).disabled(!editable)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 3)
    }
    .frame(minHeight: 35, maxHeight: .infinity)
  }

  private func checklistLine(_ line: String) -> (done: Bool, text: String)? {
    if line.hasPrefix("- [ ] ") { return (false, String(line.dropFirst(6))) }
    if line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") { return (true, String(line.dropFirst(6))) }
    return nil
  }

  private func replaceLine(_ index: Int, with value: String) {
    var lines = deck.noteEditor?.content.body.components(separatedBy: "\n") ?? []
    guard lines.indices.contains(index) else { return }
    lines[index] = value
    deck.changeNoteBody(lines.joined(separator: "\n"))
  }

  private var allNotes: [DeckNoteItem] {
    deck.snapshot.notes.allItems.sorted {
      if $0.updatedAt != $1.updatedAt { return ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
      return $0.id < $1.id
    }
  }

  private var filteredNotes: [DeckNoteItem] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return allNotes.filter {
      needle.isEmpty || $0.title.localizedCaseInsensitiveContains(needle) ||
        $0.body.localizedCaseInsensitiveContains(needle)
    }
  }

  private var listBack: some View {
    Button {
      focus = nil
      deck.returnToNoteEditor()
    } label: {
      Label("便签", systemImage: "chevron.left")
        .font(.system(size: 10)).foregroundStyle(noteMuted)
    }.buttonStyle(.plain).fixedSize(horizontal: true, vertical: false)
  }

  private var listCount: some View {
    Text("\(allNotes.count) 条")
      .font(.system(size: 10)).foregroundStyle(noteMuted)
      .fixedSize(horizontal: true, vertical: false)
  }

  private var listNew: some View {
    action("新建", symbol: "plus", tint: noteGold, fill: noteGold.opacity(0.18)) {
      deck.newQuickNote()
    }.disabled(readError != nil || !deck.snapshot.notes.loaded)
      .fixedSize(horizontal: true, vertical: false)
  }

  private func listSearch(wide: Bool) -> some View {
    HStack(spacing: 4) {
      Image(systemName: "magnifyingglass").foregroundStyle(noteMuted)
      TextField("搜索", text: $query).textFieldStyle(.plain).font(.system(size: 10))
        .focused($focus, equals: .search)
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(noteMuted)
        }.buttonStyle(.plain)
      }
    }.padding(.horizontal, 7)
      .frame(minWidth: 55, idealWidth: 75, maxWidth: wide ? .infinity : 90)
      .frame(height: 21).background(noteCard, in: Capsule())
  }

  private var listHeader: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 7) {
        listBack
        Text("所有便签").font(.system(size: 12, weight: .medium)).fixedSize(horizontal: true, vertical: false)
        listCount
        Spacer(minLength: 2)
        listSearch(wide: false)
        listNew
      }.frame(minWidth: 400, alignment: .leading)
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 7) {
          listBack
          Text("所有便签").font(.system(size: 12, weight: .medium)).lineLimit(1)
          listCount
          Spacer(minLength: 2)
          listNew
        }
        listSearch(wide: true)
      }
    }
  }

  private var listPage: some View {
    VStack(alignment: .leading, spacing: 6) {
      listHeader
      if let error = readError ?? deck.noteActionError {
        HStack {
          Text(error).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2)
          Spacer(minLength: 0)
          if readError == nil { Button("关闭") { deck.dismissListNoteError() }.buttonStyle(.plain).foregroundStyle(noteMuted) }
        }
      }
      Group {
        if filteredNotes.isEmpty {
          Spacer(minLength: 5)
          HStack {
            Spacer()
            VStack(spacing: 7) {
              Text(deck.snapshot.notes.loaded ? (allNotes.isEmpty ? "暂无便签" : "没有符合条件的便签") : "等待同步…")
                .font(.system(size: 12)).foregroundStyle(noteMuted)
              if !allNotes.isEmpty {
                Button("清空筛选") { query = "" }
                  .buttonStyle(.plain).foregroundStyle(noteGold)
              }
            }
            Spacer()
          }
          Spacer()
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(filteredNotes) { item in
                HStack(spacing: 3) {
                Button { deck.selectQuickNote(item) } label: {
                  HStack(alignment: .center, spacing: 7) {
                    Circle().fill(noteMuted)
                      .frame(width: 5, height: 5)
                    VStack(alignment: .leading, spacing: 4) {
                      Text(item.displayTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .foregroundStyle(noteText)
                      Text(item.summary.isEmpty ? "暂无正文" : item.summary)
                        .font(.system(size: 9)).foregroundStyle(noteMuted).lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Text(noteDate(item.updatedAt, editing: false))
                      .font(.system(size: 9)).foregroundStyle(noteMuted).frame(width: 42, alignment: .trailing)
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(noteMuted)
                  }
                  .padding(.horizontal, 3)
                  .frame(minHeight: 37)
                  .contentShape(Rectangle())
                }.buttonStyle(.plain)
                  .accessibilityLabel(item.displayTitle)
                  .disabled(deck.noteDeletionPending)
                  Button {
                    deleteDraft = nil
                    deleteItem = item
                    confirmDelete = true
                  } label: {
                    Image(systemName: "trash")
                      .font(.system(size: 11)).foregroundStyle(noteMuted)
                      .frame(width: 27, height: 29)
                      .background(noteCard, in: RoundedRectangle(cornerRadius: 7))
                  }.buttonStyle(.plain)
                    .disabled(readError != nil || deck.hasUnsavedNoteDraft || UUID(uuidString: item.id) == nil)
                    .help("删除这条便签")
                    .accessibilityLabel("删除" + item.displayTitle)
                }
                Rectangle().fill(noteLine).frame(height: 0.5).padding(.leading, 14)
              }
            }
          }
          .scrollIndicators(.visible)
        }
      }
      .openDashboardGlassGroup(padding: 4)
    }
  }

  private func noteDate(_ date: Date?, editing: Bool) -> String {
    guard let date else { return editing ? "未保存" : "—" }
    let calendar = Calendar.current
    if Date().timeIntervalSince(date) >= 0 && Date().timeIntervalSince(date) < 60 {
      return editing ? "刚刚编辑" : "刚刚"
    }
    if calendar.isDateInToday(date) {
      let fmt = DateFormatter(); fmt.dateFormat = "HH:mm"
      return fmt.string(from: date)
    }
    if calendar.isDateInYesterday(date) { return "昨天" }
    let fmt = DateFormatter(); fmt.dateFormat = "MM/dd"
    return fmt.string(from: date)
  }
}
