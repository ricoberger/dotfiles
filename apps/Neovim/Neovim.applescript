-- Neovim.app - Open files from Finder in Neovim via Rex.
--
-- Compiled into an application bundle via "osacompile" (see install.sh). Because
-- it declares an "on open" handler, Finder lists it under "Open With" for every
-- file type and passes the selected files as an Apple Event (not argv), so
-- multi-file selections are handled correctly.
--
-- Opens a temporary Rex session running Neovim (auto-closing the session on :q)
-- and switches the existing local Rex window to it (opening a new window only if
-- Rex has no open window).

on openInRex(sessionLabel, cwd, fileArgs)
	set sh to "export PATH=\"/opt/homebrew/bin:/usr/local/bin:$PATH\"; " & ¬
		"REX=\"$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex\"; " & ¬
		"[ -x \"$REX\" ] || REX=\"$(command -v rex)\"; " & ¬
		"[ -x \"$REX\" ] || { echo 'rex CLI not found' >&2; exit 1; }; " & ¬
		"label=$1; cwd=$2; shift 2; " & ¬
		"open -a Rex; " & ¬
		"if [ $# -gt 0 ]; then " & ¬
		"  out=$(\"$REX\" new \"$label\" -c \"$cwd\" --interactive --json -- nvim -- \"$@\"); " & ¬
		"else " & ¬
		"  out=$(\"$REX\" new \"$label\" -c \"$cwd\" --interactive --json -- nvim); " & ¬
		"fi; " & ¬
		"sid=$(printf '%s' \"$out\" | jq -r '.session_id // empty'); " & ¬
		"[ -n \"$sid\" ] || exit 1; " & ¬
		"client=''; " & ¬
		"for _ in 1 2 3 4 5 6 7 8 9 10; do " & ¬
		"  client=$(\"$REX\" client ls --json 2>/dev/null | jq -r '.clients[]? | select(.info.kind == \"app\" and .principal.transport == \"unix\") | .client_id // empty' | head -n 1); " & ¬
		"  [ -n \"$client\" ] && break; " & ¬
		"  sleep 0.3; " & ¬
		"done; " & ¬
		"[ -n \"$client\" ] || exit 0; " & ¬
		"if ! \"$REX\" -C \"$client\" do session.select session_id=\"$sid\" >/dev/null 2>&1; then " & ¬
		"  \"$REX\" -C \"$client\" do client.window.new >/dev/null 2>&1 || true; " & ¬
		"  sleep 0.3; " & ¬
		"  \"$REX\" -C \"$client\" do session.select session_id=\"$sid\" >/dev/null 2>&1 || true; " & ¬
		"fi"
	do shell script "/bin/sh -c " & quoted form of sh & " sh " & ¬
		quoted form of sessionLabel & " " & quoted form of cwd & fileArgs
end openInRex

-- Launched by double-clicking the app itself (no files): open a plain Neovim in
-- the home directory.
on run
	openInRex("Neovim", system attribute "HOME", "")
end run

-- Launched by opening one or more files from Finder: open them all as buffers in
-- a single Neovim, with the working directory set to the first file's folder.
on open theFiles
	set firstPath to POSIX path of (item 1 of theFiles)
	set cwd to do shell script "dirname " & quoted form of firstPath
	set baseName to do shell script "basename " & quoted form of firstPath

	set fileArgs to ""
	repeat with f in theFiles
		set fileArgs to fileArgs & " " & quoted form of (POSIX path of f)
	end repeat

	openInRex(baseName, cwd, fileArgs)
end open
