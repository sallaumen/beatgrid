import Foundation

let release = try JSONDecoder().decode(Release.self, from: Data("""
{"tag_name":"mac-12","assets":[{"name":"beatgrid-arm64.tar.gz","digest":"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}]}
""".utf8))

var lookups = 0
func latest() -> Release { lookups += 1; return release }
let offline = try Update.candidate(current: "mac-9", manual: false, latest: latest)
precondition(offline == nil && lookups == 0)
let newer = try Update.candidate(current: "mac-9", manual: true, latest: latest)
precondition(newer?.tag == "mac-12" && lookups == 1)
for installed in ["mac-12", "mac-13"] {
    let none = try Update.candidate(current: installed, manual: true, latest: latest)
    precondition(none == nil)
}
let first = try Update.candidate(current: nil, manual: false, latest: latest)
precondition(first?.tag == "mac-12")
try release.verify(Data("abc".utf8), arch: "arm64")
precondition((try? release.verify(Data("abc!".utf8), arch: "arm64")) == nil)
precondition((try? release.verify(Data("abc".utf8), arch: "x86_64")) == nil)
for tag in ["../mac-12", "mac-0", "mac-1/a", "main"] {
    precondition((try? Update.number(tag)) == nil)
}
print("Offline, upgrade, downgrade, architecture and digest checks passed")
