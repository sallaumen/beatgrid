import AppKit

let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".beatgrid-mac")
let home = "http://localhost:4317/"
let repo = "sallaumen/beatgrid"
#if arch(arm64)
let arch = "arm64"
#else
let arch = "x86_64"
#endif

func run(_ file: URL, _ arguments: [String], _ failure: String) async throws {
    try await Task.detached {
        let task = Process()
        task.executableURL = file
        task.arguments = arguments
        task.currentDirectoryURL = root
        let log = root.appendingPathComponent("installation.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        try output.seekToEnd()
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Problem(failure) }
    }.value
}

@MainActor
final class Menu: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let state = root.appendingPathComponent("installed")
    private var current: String?
    private var busy = false
    private var online = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Beatgrid")
        item.button?.imagePosition = .imageLeading
        launch(false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        launch(false)
        return true
    }

    private func show(_ text: String = "") {
        item.button?.title = text.isEmpty ? " Beatgrid" : " " + text
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector? = nil) {
            let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            row.target = self
        }
        add(current.map { "Beatgrid · " + $0 } ?? "Beatgrid")
        if busy {
            add(text)
        } else {
            if online {
                add("Abrir Beatgrid", #selector(retry))
                add("Importar pasta…", #selector(pick))
                add("Mostrar biblioteca", #selector(library))
                add("Configurar contas…", #selector(accounts))
            } else {
                add("Tentar abrir novamente", #selector(retry))
            }
            menu.addItem(.separator())
            if current != nil { add("Verificar atualizações…", #selector(update)) }
            add("Ajuda e primeiros passos", #selector(help))
            add("Mostrar diagnóstico", #selector(log))
            menu.addItem(.separator())
            add("Encerrar Beatgrid", #selector(quit))
        }
        item.menu = menu
    }

    @discardableResult
    private func ask(_ title: String, _ detail: String, _ action: String? = nil) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if let action {
            alert.addButton(withTitle: action)
            alert.addButton(withTitle: "Cancelar").keyEquivalent = "\u{1b}"
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func open() { NSWorkspace.shared.open(URL(string: home)!) }
    @objc private func help() { NSWorkspace.shared.open(URL(string: "https://github.com/" + repo + "#mac")!) }
    @objc private func log() { NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent("installation.log")]) }
    @objc private func library() { NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Beatgrid")) }
    @objc private func update() { launch(true) }
    // Starting is a no-op while the server is up, and brings back one that died.
    @objc private func retry() { launch(false) }

    @objc private func pick() {
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.prompt = "Copiar caminho"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        ask("Caminho copiado", "Na próxima tela, cole com ⌘V em “Caminho da pasta ou arquivo” e clique em “Pré-visualizar caminho”.")
        NSWorkspace.shared.open(URL(string: home + "importados?origem=local")!)
    }

    @objc private func accounts() {
        let file = root.appendingPathComponent(".env")
        do {
            let entries = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            let keys = ["SOUNDCHARTS_APP_ID", "SOUNDCHARTS_API_KEY", "AUDD_API_TOKEN"]
            let labels = ["Soundcharts · App ID", "Soundcharts · API Key", "AudD · API Token"]
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            var fields = [NSSecureTextField]()
            for (key, label) in zip(keys, labels) {
                stack.addArrangedSubview(NSTextField(labelWithString: label))
                let field = NSSecureTextField()
                field.placeholderString = "Opcional"
                field.widthAnchor.constraint(equalToConstant: 310).isActive = true
                field.stringValue = entries.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } ?? ""
                stack.addArrangedSubview(field)
                fields.append(field)
            }
            let alert = NSAlert()
            alert.messageText = "Contas opcionais"
            alert.informativeText = "Use suas chaves de API. O Beatgrid salva os dados neste Mac. Apague um campo para remover a chave. As alterações valem na próxima abertura."
            stack.frame.size = stack.fittingSize
            alert.accessoryView = stack
            alert.addButton(withTitle: "Salvar")
            alert.addButton(withTitle: "Cancelar").keyEquivalent = "\u{1b}"
            NSApp.activate(ignoringOtherApps: true)
            while alert.runModal() == .alertFirstButtonReturn {
                let values = fields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard values[0].isEmpty == values[1].isEmpty else {
                    ask("Falta uma chave do Soundcharts", "Preencha App ID e API Key juntos ou deixe os dois campos vazios.")
                    continue
                }
                guard values.allSatisfy({ $0.range(of: #"[^a-zA-Z0-9_./+=:-]"#, options: .regularExpression) == nil }) else {
                    ask("Confira as chaves", "Cole apenas o valor de cada chave, sem aspas nem espaços.")
                    continue
                }
                let other = entries.filter { line in !line.isEmpty && !keys.contains(where: { line.hasPrefix($0 + "=") }) }
                let lines = other + zip(keys, values).map { $0 + "=" + $1 }
                try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
                ask("Dados salvos neste Mac", "Quando terminar o set, escolha Encerrar Beatgrid e abra de novo. As chaves ainda não foram testadas.")
                return
            }
        } catch { ask("Não foi possível acessar as contas", error.localizedDescription) }
    }

    private func command(_ tag: String, _ action: String) async throws {
        try await run(root.appendingPathComponent(tag + "/desktop"), [action],
                      action == "prepare" ? "Confira a internet e o espaço em disco. Tente novamente." :
                      "A operação não terminou. Veja “Mostrar diagnóstico” no menu do Beatgrid.")
    }

    private func fetch(_ url: String) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.setValue("Beatgrid-Mac", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Problem("O GitHub não entregou a versão solicitada. Confira a conexão e tente mais tarde.")
        }
        return data
    }

    private func install(_ release: Release) async throws {
        let tag = release.tag
        show("Baixando Beatgrid…")
        let data = try await fetch("https://github.com/\(repo)/releases/download/\(tag)/beatgrid-\(arch).tar.gz")
        try release.verify(data, arch: arch)
        let archive = root.appendingPathComponent("download.tar.gz")
        try data.write(to: archive, options: .atomic)
        defer { try? FileManager.default.removeItem(at: archive) }
        let folder = root.appendingPathComponent(tag)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", archive.path, "-C", folder.path], "Não foi possível abrir o pacote.")
        show("Preparando áudio…")
        try await command(tag, "prepare")
        if let current {
            show("Reiniciando…")
            try await command(current, "stop")
            online = false
        }
        show("Abrindo biblioteca…")
        do {
            try await command(tag, "install")
            try tag.write(to: state, atomically: true, encoding: .utf8)
            current = tag
        } catch {
            try? await command(tag, "stop")
            if let current {
                try await command(current, "start")
                online = true
            }
            throw error
        }
    }

    private func launch(_ manual: Bool) {
        guard !busy else { return }
        busy = true
        show(manual ? "Verificando…" : "Abrindo…")
        Task {
            defer { busy = false; show() }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if FileManager.default.fileExists(atPath: state.path) {
                    let installed = try String(contentsOf: state, encoding: .utf8)
                    _ = try Update.number(installed)
                    current = installed
                }
                if let current, !manual {
                    try await command(current, "start")
                } else {
                    if current == nil && !ask("Instalar o Beatgrid neste Mac?", "A primeira abertura baixa o app e as ferramentas de áudio. Reserve alguns minutos e mantenha a internet ligada. Acompanhe o progresso na barra de menus.", "Instalar") {
                        NSApp.terminate(nil)
                        return
                    }
                    let data = try await fetch("https://api.github.com/repos/\(repo)/releases/latest")
                    guard let next = try Update.candidate(current: current, manual: manual, latest: {
                        try JSONDecoder().decode(Release.self, from: data)
                    }) else {
                        ask("O Beatgrid está atualizado", "Você já tem a versão mais recente disponível.")
                        return
                    }
                    if let current, !ask("Atualizar de \(current) para \(next.tag)?", "Termine o set e aguarde a fila esvaziar antes de continuar. A instalação reinicia o Beatgrid e cria uma cópia do banco local.", "Atualizar agora") { return }
                    try await install(next)
                }
                online = true
                open()
            } catch {
                if !manual { online = false }
                ask("Não foi possível concluir", error.localizedDescription)
            }
        }
    }

    @objc private func quit() {
        guard !busy else { return }
        guard let current, online else { NSApp.terminate(nil); return }
        guard ask("Encerrar o Beatgrid?", "A reprodução e as tarefas em andamento serão interrompidas.", "Encerrar") else { return }
        busy = true
        show("Encerrando…")
        Task {
            do { try await command(current, "stop"); NSApp.terminate(nil) }
            catch { busy = false; show(); ask("Falha ao encerrar", error.localizedDescription) }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = Menu()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
