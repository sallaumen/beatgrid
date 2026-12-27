// "Depois da festa" left the app, and so do the nights it kept in this browser.
// shortcut: runs once per visit forever, delete it when every booth has opened a version with it.
const PREFIX = "beatgrid:after:v1:"

export function forgetAfterParty(storage) {
  for (const key of Object.keys(storage)) if (key.startsWith(PREFIX)) storage.removeItem(key)
}
