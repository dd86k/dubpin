/// dubpin: upgrade DUB dependencies and pin them to exact versions.
module main;

import std.algorithm.searching : canFind;
import std.algorithm.sorting : sort;
import std.file : SpanMode, dirEntries, exists, isDir, readText, write;
import std.getopt;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : baseName, buildNormalizedPath, buildPath, dirName;
import std.stdio : stderr, stdout, writefln, writeln;
import std.typecons : Nullable;
import dubpin.recipe;
import dubpin.registry;
import dubpin.semver;

/// Program version.
enum DUBPIN_VERSION = "0.1.0";

/// Command-line options.
struct Options
{
	bool dryRun; /// Report without writing.
	bool check; /// Report and fail if anything would change.
	bool pinOnly; /// Pin current versions, no upgrades.
	bool pre; /// Allow pre-release versions.
	bool verbose; /// Log HTTP activity.
	bool subpackages; /// Also process subpackage directories one level down.
	bool allowDowngrades; /// Allow targets older than the current constraint.
	bool major; /// Allow upgrades to a new major version.
	string[] only; /// Only touch these packages.
	string[] exclude; /// Never touch these packages.
	string registry = DEFAULT_REGISTRY; /// Registry base URL.
}

/// Outcome for one dependency.
enum Status
{
	changed, /// Constraint replaced.
	current, /// Already pinned to the target.
	skipped, /// Left alone on purpose.
	failed, /// Lookup error.
}

/// Planned change for one dependency.
struct Plan
{
	Dependency dep; /// Dependency.
	Status status; /// Outcome.
	string target; /// New constraint, for changed and current.
	string note; /// Reason, for skipped and failed. Newer major version for changed and current.
}

/// Shared state across recipes.
struct Context
{
	Options opt; /// Options.
	Registry registry; /// Created on first lookup so pin-only runs work without libcurl.
}

int main(string[] args)
{
	Options opt;
	bool showVersion;
	GetoptResult res = void;
	try
	{
		res = getopt(args,
			config.caseSensitive, config.bundling,
			"n|dry-run", "Show changes without writing", &opt.dryRun,
			"c|check", "Show changes, exit 1 if any (implies -n)", &opt.check,
			"p|pin-only", "Pin current versions without upgrading", &opt.pinOnly,
			"pre", "Allow pre-release versions", &opt.pre,
			"o|only", "Only process this package (repeatable)", &opt.only,
			"x|exclude", "Skip this package (repeatable)", &opt.exclude,
			"registry", "Registry URL (default: " ~ DEFAULT_REGISTRY ~ ")", &opt.registry,
			"s|subpackages", "Also process subpackage folders one level down", &opt.subpackages,
			"m|major", "Allow upgrades across major versions (breaking)", &opt.major,
			"allow-downgrades", "Allow pinning older than the current constraint", &opt.allowDowngrades,
			"v|verbose", "Log HTTP requests to stderr", &opt.verbose,
			"version", "Print version and exit", &showVersion,
		);
	}
	catch (Exception e)
	{
		stderr.writeln("error: ", e.msg);
		return 2;
	}

	if (res.helpWanted)
	{
		defaultGetoptPrinter(
			"Upgrade DUB dependencies and pin them to exact versions.\n\n" ~
			"Usage: dubpin [options] [PROJECT_DIR|RECIPE...]\n",
			res.options);
		return 0;
	}
	if (showVersion)
	{
		writeln("dubpin ", DUBPIN_VERSION);
		return 0;
	}
	if (opt.check) opt.dryRun = true;
	while (opt.registry.length && opt.registry[$ - 1] == '/')
		opt.registry = opt.registry[0 .. $ - 1];

	if (opt.verbose)
	{
		import ddlogger : ConsoleAppender, LogLevel, logAddAppender, logSetLevels, logUpTo;
		logAddAppender(new ConsoleAppender());
		logSetLevels(logUpTo(LogLevel.debugging));
	}

	string[] paths = args.length > 1 ? args[1 .. $] : ["."];
	Context ctx = Context(opt);
	bool pending, failed;

	/// Load and process one recipe, returning it, or Recipe.init on error.
	Recipe run(string path, const(Recipe) *parent)
	{
		try
		{
			Recipe recipe = loadRecipe(path);
			final switch (processRecipe(ctx, recipe, parent))
			{
			case Status.changed: pending = true; break;
			case Status.failed: failed = true; break;
			case Status.current, Status.skipped: break;
			}
			return recipe;
		}
		catch (Exception e)
		{
			stderr.writeln("error: ", path, ": ", e.msg);
			failed = true;
			return Recipe.init;
		}
	}

	foreach (string path; paths)
	{
		Recipe parent = run(path, null);
		if (opt.subpackages == false || parent.path is null) continue;
		foreach (string sub; subpackageDirs(dirName(parent.path)))
			run(sub, &parent);
	}

	if (failed) return 1;
	if (opt.check && pending) return 1;
	return 0;
}

/// Subdirectories of dir holding a recipe, sorted, hidden ones skipped.
string[] subpackageDirs(string dir)
{
	string[] dirs;
	foreach (string entry; dirEntries(dir, SpanMode.shallow))
	{
		if (baseName(entry)[0] == '.' || isDir(entry) == false) continue;
		if (findRecipe(entry)) dirs ~= buildNormalizedPath(entry);
	}
	dirs.sort();
	return dirs;
}

/// Plan, print, and apply changes for recipe, a subpackage of parent if not null.
/// Returns changed if anything changed, failed on lookup errors.
Status processRecipe(ref Context ctx, ref Recipe recipe, const(Recipe) *parent)
{
	string[string] selected = loadSelections(buildPath(dirName(recipe.path), "dub.selections.json"));
	// Subpackages usually share the parent's selections
	if (selected.length == 0 && parent)
		selected = loadSelections(buildPath(dirName(parent.path), "dub.selections.json"));

	Plan[] plans;
	foreach (ref const Dependency dep; recipe.dependencies)
	{
		if (dep.isLocal(recipe.name)) continue;
		if (parent && parent.name.length && dep.root == parent.name) continue;
		if (ctx.opt.only.length && canFind(ctx.opt.only, dep.root) == false &&
			canFind(ctx.opt.only, dep.name) == false)
			continue;
		plans ~= planDependency(ctx, dep, selected);
	}

	writeln(recipe.path);
	if (plans.length == 0)
	{
		writeln("  no registry dependencies");
		return Status.current;
	}

	size_t nameWidth, fromWidth;
	foreach (ref const Plan p; plans)
	{
		if (p.dep.name.length > nameWidth) nameWidth = p.dep.name.length;
		if (p.dep.constraint.length > fromWidth) fromWidth = p.dep.constraint.length;
	}

	Edit[] edits;
	bool failed;
	foreach (ref const Plan p; plans)
	{
		final switch (p.status)
		{
		case Status.changed:
			writefln("  %-*s  %-*s -> %s%s", nameWidth, p.dep.name, fromWidth, p.dep.constraint, p.target,
				majorNote(p.note));
			edits ~= Edit(p.dep.start, p.dep.end, p.target);
			break;
		case Status.current:
			writefln("  %-*s  %-*s    up to date%s", nameWidth, p.dep.name, fromWidth, p.dep.constraint,
				majorNote(p.note));
			break;
		case Status.skipped:
			writefln("  %-*s  %-*s    skipped: %s", nameWidth, p.dep.name, fromWidth, p.dep.constraint, p.note);
			break;
		case Status.failed:
			writefln("  %-*s  %-*s    error: %s", nameWidth, p.dep.name, fromWidth, p.dep.constraint, p.note);
			failed = true;
			break;
		}
	}
	stdout.flush();

	if (edits.length && ctx.opt.dryRun == false)
		write(recipe.path, applyEdits(recipe.text, edits));

	if (failed) return Status.failed;
	return edits.length ? Status.changed : Status.current;
}

/// Decide the pinned constraint for dep. selected maps package names to dub.selections.json versions.
Plan planDependency(ref Context ctx, ref const Dependency dep, string[string] selected)
{
	Plan p = Plan(dep);
	if (canFind(ctx.opt.exclude, dep.root) || canFind(ctx.opt.exclude, dep.name))
		return skip(p, "excluded");

	Nullable!SemVer base = constraintBase(dep.constraint);
	if (base.isNull)
		return skip(p, "not a version");

	SemVer target;
	if (ctx.opt.pinOnly)
	{
		Nullable!SemVer sel;
		if (string *s = dep.root in selected)
			sel = parseSemVer(*s);
		if (sel.isNull == false)
			target = sel.get;
		else
		{
			// Without a selection the constraint must name a full version
			Nullable!SemVer full = parseSemVer(base.get.text);
			if (full.isNull)
				return skip(p, "partial version and no dub.selections.json entry");
			target = full.get;
		}
	}
	else
	{
		Nullable!SemVer latest;
		try
		{
			if (ctx.registry is null)
				ctx.registry = new Registry(ctx.opt.registry, "dubpin/" ~ DUBPIN_VERSION);
			latest = ctx.registry.latest(dep.root, ctx.opt.pre);
		}
		catch (Exception e)
		{
			p.status = Status.failed;
			p.note = e.msg;
			return p;
		}
		if (latest.isNull)
			return skip(p, ctx.opt.pre ? "no releases" : "no stable releases (try --pre)");
		target = latest.get;

		if (ctx.opt.major == false && compatible(base.get, target) == false)
		{
			SemVer series = base.get;
			Nullable!SemVer compat = ctx.registry.latest(dep.root, ctx.opt.pre, &series);
			if (compat.isNull)
				return skip(p, "no compatible release, latest is " ~ target.text ~ " (try --major)");
			p.note = target.text;
			target = compat.get;
		}
	}

	// e.g. a pre-release newer than the latest stable, or a stale selection
	if (base.get > target && ctx.opt.allowDowngrades == false)
		return skip(p, (ctx.opt.pinOnly ? "selected " : "latest ") ~ target.text ~ " is older");

	p.target = "==" ~ target.text;
	p.status = p.target == dep.constraint ? Status.current : Status.changed;
	return p;
}

/// Hint for a newer major version, or empty if none.
string majorNote(string newer)
{
	return newer.length ? "  (" ~ newer ~ " with --major)" : null;
}

/// Plan p marked as skipped with a reason.
Plan skip(Plan p, string note)
{
	p.status = Status.skipped;
	p.note = note;
	return p;
}

/// Package versions from a dub.selections.json file, or an empty map if missing or unreadable.
string[string] loadSelections(string path)
{
	string[string] map;
	if (exists(path) == false || isDir(path)) return map;

	JSONValue j;
	try j = parseJSON(readText(path));
	catch (JSONException e)
	{
		stderr.writeln("warning: ", path, ": ", e.msg);
		return map;
	}
	if (j.type != JSONType.object) return map;

	if (const(JSONValue) *jversions = "versions" in j)
	{
		if (jversions.type != JSONType.object) return map;
		foreach (string name, ref const JSONValue v; jversions.object)
		{
			if (v.type == JSONType.string)
				map[name] = v.str;
			else if (v.type == JSONType.object)
				if (const(JSONValue) *jver = "version" in v)
					if (jver.type == JSONType.string) map[name] = jver.str;
		}
	}
	return map;
}
