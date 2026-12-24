/// Terminal output helpers.
module dubpin.term;

import std.process : environment;
import std.stdio : File, stderr, stdout;

/// Print a warning line to stderr, in yellow on a terminal unless NO_COLOR is set.
void warn(A...)(A args)
{
	stdout.flush();
	if (useColor(stderr))
		stderr.writeln("\x1b[33mwarning: ", args, "\x1b[0m");
	else
		stderr.writeln("warning: ", args);
}

/// True if f is a terminal that takes ANSI colors and NO_COLOR is unset or empty.
private bool useColor(File f)
{
	if (environment.get("NO_COLOR").length) return false;
	version (Windows)
	{
		import core.sys.windows.windows : DWORD, GetConsoleMode;
		enum DWORD VT_PROCESSING = 0x0004; // ENABLE_VIRTUAL_TERMINAL_PROCESSING
		DWORD mode;
		return GetConsoleMode(f.windowsHandle, &mode) && (mode & VT_PROCESSING);
	}
	else
	{
		import core.sys.posix.unistd : isatty;
		return isatty(f.fileno) == 1;
	}
}
