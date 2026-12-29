-- press.applescript <button> <seconds>: waits for a Beatgrid dialog with that button, says its text, presses it.
on run argv
  set wanted to item 1 of argv
  repeat (item 2 of argv as integer) times
    tell application "System Events"
      if exists process "Beatgrid" then
        tell process "Beatgrid"
          repeat with w in windows
            if exists button wanted of w then
              set said to ""
              repeat with t in static texts of w
                set said to said & (value of t as text) & " | "
              end repeat
              set seen to ""
              repeat with b in buttons of w
                set seen to seen & "[" & (name of b as text) & "] "
              end repeat
              click button wanted of w
              return said & seen
            end if
          end repeat
        end tell
      end if
    end tell
    delay 1
  end repeat
  error "no dialog with " & wanted
end run
