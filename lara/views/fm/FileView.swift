//
//  FileView.swift
//  lara
//
//  Created by lunginspector on 5/22/26.
//

import SwiftUI
import Combine
import _AVKit_SwiftUI

enum santanderpreview {
    case loading
    case text(String, Bool)
    case image(UIImage)
    case media(URL)
    case error(String)
}

final class santanderfilemodel: ObservableObject {
    @Published var preview: santanderpreview = .loading
    @Published var text: String = ""
    @Published var original: String = ""
    @Published var editable: Bool = false
    @Published var exporturl: URL?

    private var token = UUID()

    func load(item: santanderitem, readsbx: Bool) {
        let token = UUID()
        self.token = token
        preview = .loading
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = santanderfs.loadfile(item: item, readsbx: readsbx)
            let outurl = santanderfs.preparetemp(item: item, readsbx: readsbx, maxbytes: 128 * 1024 * 1024)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.token == token else { return }
                self.preview = loaded.preview
                self.text = loaded.text
                self.original = loaded.text
                self.editable = loaded.editable
                self.exporturl = outurl
            }
        }
    }

    func cancel() {
        token = UUID()
    }
}

struct santanderfileview: View {
    let item: santanderitem
    let readsbx: Bool
    let writevfs: Bool

    @StateObject private var model = santanderfilemodel()
    @State private var editing = false
    @State private var query = ""
    @State private var msg: santandermsg?
    @State private var showexport = false

    var body: some View {
        Group {
            switch model.preview {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .text(value, canedit):
                if editing && canedit {
                    TextEditor(text: $model.text)
                        .font(.system(.body, design: .monospaced))
                        .padding(.horizontal, 4)
                } else {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                            TextField("Search in file", text: $query)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if !query.isEmpty {
                                Button {
                                    query = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        Divider()
                        ScrollView {
                            Text(highlighted(text: value, query: query))
                                .font(.system(.body, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                                .textSelection(.enabled)
                        }
                    }
                }

            case let .image(img):
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                }

            case let .media(url):
                VideoPlayer(player: AVPlayer(url: url))
                    .ignoresSafeArea(edges: .bottom)

            case let .error(err):
                ScrollView {
                    Text(L(err))
                        .font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle(item.name)
        .onAppear {
            model.load(item: item, readsbx: readsbx)
        }
        .onDisappear {
            model.cancel()
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if caneditfile {
                    Button(L(editing ? "Save" : "Edit")) {
                        if editing {
                            save()
                        } else {
                            startedit()
                        }
                    }
                }

                if model.exporturl != nil {
                    Button {
                        showexport = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .alert(item: $msg) { msg in
            Alert(title: Text(msg.title), message: Text(msg.text), dismissButton: .default(Text("OK")))
        }
        .fileExporter(
            isPresented: $showexport,
            document: santanderfiledoc(url: model.exporturl ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("empty")),
            contentType: item.type ?? .data,
            defaultFilename: item.name
        ) { result in
            if case .failure(let err) = result {
                msg = santandermsg(title: "Export Failed", text: err.localizedDescription)
            }
        }
    }

    private var caneditfile: Bool {
        switch model.preview {
        case let .text(_, canedit):
            return canedit && (readsbx || writevfs)
        default:
            return false
        }
    }

    private func startedit() {
        guard model.editable else {
            msg = santandermsg(title: "Edit Unavailable", text: "This file type isn't editable in the viewer.")
            return
        }
        editing = true
        model.text = model.original
    }

    private func save() {
        let data: Data

        if item.path.hasSuffix(".plist") {
            do {
                let obj = try PropertyListSerialization.propertyList(
                    from: Data(model.text.utf8),
                    options: [],
                    format: nil
                )

                data = try PropertyListSerialization.data(
                    fromPropertyList: obj,
                    format: .binary,
                    options: 0
                )
            } catch {
                msg = santandermsg(
                    title: "Save Failed",
                    text: "Invalid plist format."
                )
                return
            }
        } else {
            data = Data(model.text.utf8)
        }

        let ok = santanderfs.writefile(path: item.path, data: data, readsbx: readsbx, writevfs: writevfs)
        if ok {
            editing = false
            model.original = model.text
            model.preview = .text(model.text, true)
            msg = santandermsg(title: "Saved", text: "File updated.")
            if !readsbx {
                model.exporturl = santanderfs.preparetemp(item: item, readsbx: readsbx, maxbytes: 128 * 1024 * 1024)
            }
        } else {
            msg = santandermsg(title: "Save Failed", text: writevfs ? "VFS overwrite failed." : "Unable to write file.")
        }
    }

    private func highlighted(text: String, query: String) -> AttributedString {
        var out = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return out }

        var scan = text.startIndex..<text.endIndex
        while let found = text.range(of: q, options: [.caseInsensitive], range: scan, locale: .current) {
            if let lower = AttributedString.Index(found.lowerBound, within: out),
               let upper = AttributedString.Index(found.upperBound, within: out) {
                out[lower..<upper].backgroundColor = .yellow.opacity(0.35)
            }

            if found.upperBound == text.endIndex {
                break
            }
            scan = found.upperBound..<text.endIndex
        }
        return out
    }
}

struct santanderloadedfile {
    let preview: santanderpreview
    let text: String
    let editable: Bool
}
