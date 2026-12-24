/// dubpin: upgrade DUB dependencies and pin them to exact versions.
module main;

import std.algorithm.searching : canFind, startsWith;
import std.algorithm.sorting : sort;
import std.file : SpanMode, dirEntries, exists, isDir, readText, write;
import std.getopt;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : baseName, buildNormalizedPath, buildPath, dirName;
import std.stdio : stderr, stdout, writefln, writeln;
import std.typecons : Nullable;
import dubpin.git;
import dubpin.recipe;
import dubpin.registry;
import dubpin.semver;
import dubpin.term;

/// Program version.
enum DUBPIN_VERSION = "0.1.0";

/// Command-line options.
struct Options
{
	bool dryRun; /// Report without writing.
	bool check; /// Report and fail if anything would change.
	bool pinOnly; /// Pin current versions, no upgrades.
	bool pre; /// Allow pre-release versions.
	bool verbose; /// Log HTTP requests and git commands.
	bool subpackages; /// Also process subpackage directories one level down.
	bool allowDowngrades; /// Allow targets older than the current constraint.
	bool major; /// Allow upgrades to a new major version.
	bool toCommit; /// Turn registry versions into repository commits.
	bool toVersion; /// Turn repository commits into registry versions.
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
	Edit[] edits; /// Recipe edits, for changed.
	string from; /// Current constraint for display.
	string to; /// New constraint for display.
	string note; /// Reason, for skipped and failed. Newer major version for changed and current.
}

/// Shared state across recipes.
struct Context
{
	Options opt; /// Options.
	Registry registry; /// Created on first lookup so pin-only runs work without libcurl.
	Git git; /// Git client.
	size_t gitSkipped; /// Repository dependencies skipped because git is missing.
	bool[string] warnedUrls; /// Repositories already warned about.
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
			"to-commit", "Turn registry versions into repository commits", &opt.toCommit,
			"to-version", "Turn repository commits into registry versions, if released there", &opt.toVersion,
			"allow-downgrades", "Allow pinning older than the current constraint", &opt.allowDowngrades,
			"v|verbose", "Log HTTP requests and git commands to stderr", &opt.verbose,
			"version", "Print version and build date, then exit", &showVersion,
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
		writeln("built  ", __TIMESTAMP__);
		return 0;
	}
	if (opt.toCommit && opt.toVersion)
	{
		stderr.writeln("error: --to-commit and --to-version cannot be combined");
		return 2;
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
	ctx.git = new Git();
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

	if (ctx.gitSkipped)
		warn("git not found, skipping ", ctx.gitSkipped, " repository ",
			ctx.gitSkipped == 1 ? "dependency" : "dependencies");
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

	/// True if dep is local or left out by --only.
	bool ignored(ref const Dependency dep)
	{
		if (dep.isLocal(recipe.name)) return true;
		if (parent && parent.name.length && dep.root == parent.name) return true;
		return ctx.opt.only.length && canFind(ctx.opt.only, dep.root) == false &&
			canFind(ctx.opt.only, dep.name) == false;
	}

	Plan[] plans;
	foreach (ref const Dependency dep; recipe.dependencies)
		if (ignored(dep) == false) plans ~= planDependency(ctx, recipe, dep, selected);
	foreach (ref const RepoDependency dep; recipe.repositories)
		if (ignored(dep.base) == false) plans ~= planRepository(ctx, dep);
	plans.sort!((a, b) => a.dep.start < b.dep.start);

	writeln(recipe.path);
	if (plans.length == 0)
	{
		writeln("  no registry or repository dependencies");
		return Status.current;
	}

	size_t nameWidth, fromWidth;
	foreach (ref const Plan p; plans)
	{
		if (p.dep.name.length > nameWidth) nameWidth = p.dep.name.length;
		if (p.from.length > fromWidth) fromWidth = p.from.length;
	}

	Edit[] edits;
	bool failed;
	foreach (ref const Plan p; plans)
	{
		final switch (p.status)
		{
		case Status.changed:
			writefln("  %-*s  %-*s -> %s%s", nameWidth, p.dep.name, fromWidth, p.from, p.to,
				majorNote(p.note));
			edits ~= p.edits;
			break;
		case Status.current:
			writefln("  %-*s  %-*s    up to date%s", nameWidth, p.dep.name, fromWidth, p.from,
				majorNote(p.note));
			break;
		case Status.skipped:
			writefln("  %-*s  %-*s    skipped: %s", nameWidth, p.dep.name, fromWidth, p.from, p.note);
			break;
		case Status.failed:
			writefln("  %-*s  %-*s    error: %s", nameWidth, p.dep.name, fromWidth, p.from, p.note);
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
Plan planDependency(ref Context ctx, ref const Recipe recipe, ref const Dependency dep, string[string] selected)
{
	Plan p = Plan(dep);
	p.from = dep.constraint;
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
		const(SemVer)[] versions;
		try versions = registryOf(ctx).versions(dep.root);
		catch (Exception e)
		{
			p.status = Status.failed;
			p.note = e.msg;
			return p;
		}
		if (pickTarget(p, target, base.get, versions, ctx.opt) == false) return p;
	}

	// e.g. a pre-release newer than the latest stable, or a stale selection
	if (base.get > target && ctx.opt.allowDowngrades == false)
		return skip(p, (ctx.opt.pinOnly ? "selected " : "latest ") ~ target.text ~ " is older");

	if (ctx.opt.toCommit)
	{
		PackageSource src;
		try src = registryOf(ctx).source(dep.root);
		catch (Exception e)
		{
			p.status = Status.failed;
			p.note = e.msg;
			return p;
		}
		Nullable!Commit commit = src.releases.commitOf(target);
		if (src.repository && commit.isNull == false)
		{
			p.to = commit.get.abbrev ~ " (" ~ target.text ~ ")";
			p.edits = toRepositoryEdits(recipe, dep, src.repository, commit.get.hash);
			p.status = Status.changed;
			return p;
		}
		warn(dep.name, ": no known ", src.repository ? "commit for " ~ target.text : "git repository",
			", keeping version");
	}

	p.to = "==" ~ target.text;
	p.edits = [Edit(dep.start, dep.end, p.to)];
	p.status = p.to == dep.constraint ? Status.current : Status.changed;
	return p;
}

/// Registry client of ctx, created on first use.
Registry registryOf(ref Context ctx)
{
	if (ctx.registry is null)
		ctx.registry = new Registry(ctx.opt.registry, "dubpin/" ~ DUBPIN_VERSION);
	return ctx.registry;
}

/// Decide the commit for a repository dependency from the version tags or default branch of its remote.
Plan planRepository(ref Context ctx, ref const RepoDependency dep)
{
	Plan p = Plan(dep.base);
	p.from = dep.constraint;
	if (canFind(ctx.opt.exclude, dep.root) || canFind(ctx.opt.exclude, dep.name))
		return skip(p, "excluded");

	Nullable!Commit parsed = parseCommit(dep.constraint);
	if (parsed.isNull)
		return skip(p, "not a commit hash");
	Commit commit = parsed.get;
	p.from = commit.abbrev;

	if (ctx.opt.toVersion)
	{
		PackageSource src;
		try src = registryOf(ctx).source(dep.root);
		catch (PackageNotFoundException) {} // Same as having no releases
		catch (Exception e)
		{
			p.status = Status.failed;
			p.note = e.msg;
			return p;
		}
		// Matching commits, not tags, keeps forks from becoming upstream versions
		Nullable!SemVer released = src.releases.versionOf(commit);
		if (released.isNull == false)
			return planVersion(ctx, p, dep, released.get, src.releases.versions);
		warn(dep.name, ": commit ", commit.abbrev, " is not a registry release, keeping commit");
	}

	// A commit is already a pin
	if (ctx.opt.pinOnly)
	{
		p.status = Status.current;
		return p;
	}

	string url = parseGitUrl(dep.repository);
	if (url is null)
		return skip(p, "not a git repository");

	Releases releases;
	try releases = ctx.git.releases(url);
	catch (GitMissingException)
	{
		++ctx.gitSkipped;
		return skip(p, "git not found");
	}
	catch (Exception e)
	{
		if (url !in ctx.warnedUrls)
			warn(dep.name, ": cannot list tags of ", url, ", skipping");
		ctx.warnedUrls[url] = true;
		return skip(p, e.msg);
	}

	Nullable!SemVer base = releases.versionOf(commit);
	if (base.isNull)
		return planHead(p, dep, commit, releases);
	p.from = commit.abbrev ~ " (" ~ base.get.text ~ ")";

	SemVer target;
	if (pickTarget(p, target, base.get, releases.versions, ctx.opt) == false) return p;
	if (base.get > target && ctx.opt.allowDowngrades == false)
		return skip(p, "latest " ~ target.text ~ " is older");
	if (base.get == target)
	{
		p.status = Status.current;
		return p;
	}

	Commit next = releases.commitOf(target).get;
	p.edits = [Edit(dep.start, dep.end, next.hash)];
	p.to = next.abbrev ~ " (" ~ target.text ~ ")";
	p.status = Status.changed;
	return p;
}

/// Plan moving a repository dependency at an untagged commit to the tip of the default branch.
Plan planHead(Plan p, ref const RepoDependency dep, Commit commit, ref const Releases releases)
{
	if (releases.head.isNull)
		return skip(p, "no matching version tag or default branch");
	Commit head = releases.head.get;
	if (head.hash.startsWith(commit.hash))
	{
		p.status = Status.current;
		return p;
	}

	Nullable!SemVer ver = releases.versionOf(head);
	p.edits = [Edit(dep.start, dep.end, head.hash)];
	p.to = head.abbrev ~ " (" ~ (ver.isNull ? "HEAD" : ver.get.text) ~ ")";
	p.status = Status.changed;
	return p;
}

/// Plan turning a repository dependency at version base into a registry version, upgraded if possible.
Plan planVersion(ref Context ctx, Plan p, ref const RepoDependency dep, SemVer base, const(SemVer)[] versions)
{
	p.from ~= " (" ~ base.text ~ ")";

	SemVer target = base;
	if (ctx.opt.pinOnly == false)
	{
		// The conversion goes ahead at base when there is no upgrade
		Plan upgrade = p;
		SemVer best;
		if (pickTarget(upgrade, best, base, versions, ctx.opt) &&
			(best > base || ctx.opt.allowDowngrades))
		{
			target = best;
			p.note = upgrade.note;
		}
	}

	p.to = "==" ~ target.text;
	p.edits = toVersionEdits(dep, p.to);
	p.status = Status.changed;
	return p;
}

/// Set target to the best upgrade from base in an ascending version list.
/// Returns false with p marked as skipped if there is none.
bool pickTarget(ref Plan p, out SemVer target, SemVer base, const(SemVer)[] versions, ref const Options opt)
{
	Nullable!SemVer latest = latestVersion(versions, opt.pre);
	if (latest.isNull)
	{
		p = skip(p, opt.pre ? "no releases" : "no stable releases (try --pre)");
		return false;
	}
	target = latest.get;
	if (opt.major || compatible(base, target)) return true;

	Nullable!SemVer compat = latestVersion(versions, opt.pre, &base);
	if (compat.isNull)
	{
		p = skip(p, "no compatible release, latest is " ~ target.text ~ " (try --major)");
		return false;
	}
	p.note = target.text;
	target = compat.get;
	return true;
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
		warn(path, ": ", e.msg);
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
