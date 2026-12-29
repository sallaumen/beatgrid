-- menu.applescript <item>: opens the menu next to the wave and picks an item. "list" only names them.
on run argv
  set wanted to item 1 of argv
  tell application "System Events" to tell process "Beatgrid"
    set top to menu bar item 1 of menu bar (count of menu bars)
    ignoring application responses
      perform action "AXPress" of top
    end ignoring
    delay 2
    set names to name of menu items of menu 1 of top
    if wanted is "list" then
      key code 53
    else
      click menu item wanted of menu 1 of top
    end if
    set AppleScript's text item delimiters to " · "
    return names as text
  end tell
end run
