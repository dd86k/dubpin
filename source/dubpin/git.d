/// Release tag and default branch lookups on remote git repositories through git(1).
module dubpin.git;

import std.algorithm.searching : startsWith;
import std.algorithm.sorting : sort;
import std.ascii : isHexDigit;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.process : Config, ProcessException, environment, escapeShellCommand, execute;
import std.string : endsWith, indexOf, lineSplitter, strip, toLower;
import std.typecons : Nullable, Tuple, nullable;
import ddlogger : logDebug;
import dubpin.semver;

/// Thrown when git(1) cannot be started.
class GitMissingException : Exception
{
	/// Create with the reason git could not start.
	this(string msg)
	{
		super(msg);
	}
}

/// Commit hash, possibly abbreviated.
struct Commit
{
	string hash; /// Lowercase hexadecimal digits.

	/// Hash cut for display.
	string abbrev() const
	{
		return hash.length > 7 ? hash[0 .. 7] : hash;
	}
}

/// Parse a full or abbreviated (7 digits or more) commit hash, or null if s is not one.
Nullable!Commit parseCommit(string s)
{
	if (s.length < 7 || s.length > 64) return Nullable!Commit.init;
	foreach (char c; s)
		if (isHexDigit(c) == false) return Nullable!Commit.init;
	return nullable(Commit(s.toLower));
}

/// Git URL from a DUB repository value ("git+https://..."), or null if it is another kind.
string parseGitUrl(string repository)
{
	enum PREFIX = "git+";
	if (repository.startsWith(PREFIX) == false || repository.length == PREFIX.length) return null;
	return repository[PREFIX.length .. $];
}

/// Version tag and the commit it points to.
struct Release
{
	SemVer ver; /// Version, without the "v" prefix.
	Commit commit; /// Tagged commit.
}

/// Version tags of a repository in ascending order, and its default branch.
struct Releases
{
	Release[] list; /// Releases.
	Nullable!Commit head; /// Tip of the default branch, or null if unknown.

	/// Versions in ascending order.
	SemVer[] versions() const
	{
		SemVer[] v;
		foreach (ref const Release r; list) v ~= r.ver;
		return v;
	}

	/// Newest version tagged on commit, or null if none.
	Nullable!SemVer versionOf(Commit commit) const
	{
		foreach_reverse (ref const Release r; list)
			if (r.commit.hash.startsWith(commit.hash)) return nullable(cast(SemVer)r.ver);
		return Nullable!SemVer.init;
	}

	/// Commit tagged with ver, or null if not listed.
	Nullable!Commit commitOf(SemVer ver) const
	{
		foreach (ref const Release r; list)
			if (r.ver.text == ver.text) return nullable(cast(Commit)r.commit);
		return Nullable!Commit.init;
	}
}

/// Git client with a per-repository cache.
final class Git
{
	/// Version tags and default branch of the repository at url.
	/// Throws: GitMissingException if git cannot start, Exception if the lookup failed.
	Releases releases(string url)
	{
		if (Lookup *cached = url in cache)
		{
			if (cached.error) throw new Exception(cached.error);
			return cached.releases;
		}

		if (env is null) env = quietEnvironment();
		// "--" stops a url starting with a dash from being read as an option
		Tuple!(int, "status", string, "output") res = run(
			["git", "ls-remote", "--", url, "HEAD", "refs/tags/*"], env);

		Lookup l;
		if (res.status)
			l.error = "git ls-remote failed";
		else
			l.releases = parseReleases(res.output);
		cache[url] = l;
		logDebug("%d version tags on %s", l.releases.list.length, url);
		if (l.error) throw new Exception(l.error);
		return l.releases;
	}

private:
	/// Result of one repository lookup.
	static struct Lookup
	{
		Releases releases; /// Version tags.
		string error; /// Failure reason, or null.
	}

	Lookup[string] cache; /// Lookups by URL.
	string[string] env; /// Extra variables for remote commands.

	/// Run a command and return its status and stdout, logging both ends.
	static Tuple!(int, "status", string, "output") run(string[] cmd, const(string[string]) extra = null)
	{
		string prefix;
		foreach (string k, string v; extra) prefix ~= k ~ "=" ~ escapeShellCommand(v) ~ " ";
		logDebug("$ %s%s", prefix, escapeShellCommand(cmd));

		StopWatch sw = StopWatch(AutoStart.yes);
		try
		{
			Tuple!(int, "status", string, "output") res = execute(cmd, extra, Config.stderrPassThrough);
			logDebug("%s exited with %d in %d ms", cmd[0], res.status, sw.peek.total!"msecs");
			return res;
		}
		catch (ProcessException e)
		{
			logDebug("%s did not start: %s", cmd[0], e.msg);
			throw new GitMissingException(e.msg);
		}
	}

	/// Variables that make git fail when it would ask for credentials.
	static string[string] quietEnvironment()
	{
		string[string] vars = ["GIT_TERMINAL_PROMPT": "0"];
		// NOTE: GIT_SSH_COMMAND overrides the user's own ssh setup, so only set it without one
		if ("GIT_SSH_COMMAND" !in environment && "GIT_SSH" !in environment &&
			run(["git", "config", "--get", "core.sshCommand"]).output.strip.length == 0)
			vars["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes";
		return vars;
	}
}

/// Sorted releases and HEAD from "git ls-remote" output, skipping tags that are not versions.
private Releases parseReleases(string output)
{
	enum TAGS = "refs/tags/";
	enum PEELED = "^{}";

	Releases r;
	Release[string] byTag;
	foreach (string line; output.lineSplitter)
	{
		ptrdiff_t tab = line.indexOf('\t');
		if (tab < 0) continue;
		Nullable!Commit commit = parseCommit(line[0 .. tab]);
		string tag = line[tab + 1 .. $];
		if (tag == "HEAD") r.head = commit;
		if (commit.isNull || tag.startsWith(TAGS) == false) continue;
		tag = tag[TAGS.length .. $];

		// Annotated tags list the tag object, then the commit as "tag^{}"
		bool peeled = tag.endsWith(PEELED);
		if (peeled) tag = tag[0 .. $ - PEELED.length];
		if (peeled == false && tag in byTag) continue;

		Nullable!SemVer ver = parseSemVer(tag.startsWith("v") ? tag[1 .. $] : tag);
		if (ver.isNull == false) byTag[tag] = Release(ver.get, commit.get);
	}

	// DUB only knows "v" tags, so they win over a bare tag of the same version
	foreach (string tag, Release release; byTag)
		if (tag[0] == 'v' || ("v" ~ tag) !in byTag) r.list ~= release;
	r.list.sort!((a, b) => a.ver == b.ver ? a.ver.text < b.ver.text : a.ver < b.ver);
	return r;
}

unittest
{
	enum A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	enum B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
	enum C = "cccccccccccccccccccccccccccccccccccccccc";
	Releases r = parseReleases(
		A ~ "\tHEAD\n" ~
		C ~ "\trefs/tags/v1.10.0\n" ~
		B ~ "\trefs/tags/v1.2.0\n" ~
		A ~ "\trefs/tags/v1.2.0^{}\n" ~
		B ~ "\trefs/tags/1.10.0\n" ~
		B ~ "\trefs/tags/nightly\n" ~
		B ~ "\trefs/tags/2.0.0-rc.1\n");
	assert(r.list.length == 3);
	assert(r.head.get == Commit(A));
	assert(r.list[0] == Release(parseSemVer("1.2.0").get, Commit(A)));
	assert(r.commitOf(parseSemVer("1.10.0").get).get == Commit(C));
	assert(r.versionOf(parseCommit("BBBBBBB").get).get.text == "2.0.0-rc.1");
	assert(r.versionOf(parseCommit("abcdef0").get).isNull);
	assert(parseReleases("").list.length == 0);
	assert(parseReleases("").head.isNull);

	assert(parseCommit("abc").isNull);
	assert(parseCommit("~master").isNull);
	assert(parseCommit(A).get.abbrev == "aaaaaaa");

	assert(parseGitUrl("git+https://x/d.git") == "https://x/d.git");
	assert(parseGitUrl("https://x/d.git") is null);
	assert(parseGitUrl("git+") is null);
}
