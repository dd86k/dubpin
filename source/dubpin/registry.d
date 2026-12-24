/// Package version lookups on the DUB registry.
module dubpin.registry;

import std.algorithm.sorting : sort;
import std.ascii : isAlphaNum;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.typecons : Nullable;
import std.uri : encodeComponent;
import ddcurl.http : HTTPClient, HTTPResponse;
import dubpin.git : Commit, Release, Releases, parseCommit;
import dubpin.semver;

/// Default registry.
enum DEFAULT_REGISTRY = "https://code.dlang.org";

/// Thrown when the registry does not know a package.
class PackageNotFoundException : Exception
{
	/// Create for a package name.
	this(string pkg)
	{
		super("Package not found on registry: " ~ pkg);
	}
}

/// Released commits of a package and where they come from.
struct PackageSource
{
	Releases releases; /// Versions with a known commit.
	string repository; /// DUB repository value ("git+https://..."), or null if the host is unknown.
}

/// Registry client with a per-package cache.
final class Registry
{
	/// Create a client for the registry at baseUrl (no trailing slash).
	this(string baseUrl, string userAgent)
	{
		http = new HTTPClient()
			.setBaseUrl(baseUrl)
			.setUserAgent(userAgent)
			.addHeader("Accept", "application/json")
			.setMaxRedirects(5)
			.setTimeout(30_000);
	}

	/// Released versions of a package in ascending order, branches excluded.
	const(SemVer)[] versions(string pkg)
	{
		if (const(SemVer[]) *cached = pkg in cache)
			return *cached;

		// "minimize" drops readmes and recipes, the version list is all we need
		SemVer[] list = parseVersions(fetch(pkg, "?minimize=true"));
		cache[pkg] = list;
		return list;
	}

	/// Released commits and repository of a package.
	PackageSource source(string pkg)
	{
		if (PackageSource *cached = pkg in sources)
			return *cached;

		// Commits and the repository are missing from the minimized info
		PackageSource src = parseSource(fetch(pkg, null));
		sources[pkg] = src;
		return src;
	}

private:
	HTTPClient http;
	SemVer[][string] cache;
	PackageSource[string] sources;

	/// Package info response body.
	string fetch(string pkg, string query)
	{
		HTTPResponse res = http.get("/api/packages/" ~ encodeComponent(pkg) ~ "/info" ~ query);
		if (res.code == 404)
			throw new PackageNotFoundException(pkg);
		if (res.code != 200)
			throw new Exception("Registry returned HTTP " ~ codeText(res.code) ~ " for " ~ pkg);
		return res.text;
	}
}

/// Sorted versions from a package info response, skipping branches and malformed entries.
private SemVer[] parseVersions(string body)
{
	SemVer[] list;
	foreach (ref const JSONValue jv; versionObjects(parseInfo(body)))
	{
		Nullable!SemVer v = parseSemVer(stringMember(jv, "version"));
		if (v.isNull == false) list ~= v.get;
	}
	list.sort();
	return list;
}

/// Commits and repository from a full package info response.
private PackageSource parseSource(string body)
{
	JSONValue j = parseInfo(body);
	PackageSource src;
	foreach (ref const JSONValue jv; versionObjects(j))
	{
		Nullable!SemVer v = parseSemVer(stringMember(jv, "version"));
		Nullable!Commit c = parseCommit(stringMember(jv, "commitID"));
		if (v.isNull == false && c.isNull == false)
			src.releases.list ~= Release(v.get, c.get);
	}
	src.releases.list.sort!((a, b) => a.ver < b.ver);
	if (const(JSONValue) *jrepo = "repository" in j)
		src.repository = repositoryValue(*jrepo);
	return src;
}

/// DUB repository value for the registry's repository object, or null if unsupported.
private string repositoryValue(ref const JSONValue jrepo)
{
	string owner = stringMember(jrepo, "owner");
	string project = stringMember(jrepo, "project");
	if (isUrlPath(owner) == false || isUrlPath(project) == false) return null;

	string host;
	switch (stringMember(jrepo, "kind"))
	{
	case "github": host = "github.com"; break;
	case "gitlab": host = "gitlab.com"; break;
	case "bitbucket": host = "bitbucket.org"; break;
	default: return null;
	}
	return "git+https://" ~ host ~ "/" ~ owner ~ "/" ~ project ~ ".git";
}

/// True if s is safe to put unescaped in a URL path and in a recipe string.
private bool isUrlPath(string s)
{
	foreach (char c; s)
		if (isAlphaNum(c) == false && c != '-' && c != '_' && c != '.' && c != '/') return false;
	return s.length > 0;
}

/// String member of an object, or null if missing or of another type.
private string stringMember(ref const JSONValue j, string key)
{
	if (j.type != JSONType.object) return null;
	if (const(JSONValue) *jv = key in j)
		if (jv.type == JSONType.string) return jv.str;
	return null;
}

/// Package info object from a response body.
private JSONValue parseInfo(string body)
{
	JSONValue j;
	try j = parseJSON(body);
	catch (JSONException e) throw new Exception("Invalid registry response: " ~ e.msg);

	if (j.type != JSONType.object)
		throw new Exception("Invalid registry response: not an object");
	return j;
}

/// Entries of the "versions" array of a package info object.
private const(JSONValue)[] versionObjects(const JSONValue j)
{
	const(JSONValue) *jversions = "versions" in j;
	if (jversions is null || jversions.type != JSONType.array)
		throw new Exception("Invalid registry response: missing versions");
	return jversions.array;
}

/// Status code as text.
private string codeText(int code)
{
	import std.conv : to;
	return code.to!string;
}

unittest
{
	SemVer[] l = parseVersions(`{"versions":[
		{"version":"~master"},{"version":"1.0.0"},{"version":"0.10.0"},
		{"version":"1.1.0-rc.1"},{"version":"0.9.0"},{"version":"bogus"}]}`);
	string[] s;
	foreach (v; l) s ~= v.text;
	assert(s == ["0.9.0", "0.10.0", "1.0.0", "1.1.0-rc.1"]);
}

unittest
{
	enum A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	PackageSource s = parseSource(`{"repository":{"kind":"github","owner":"o","project":"p.d"},"versions":[
		{"version":"1.0.0","commitID":"` ~ A ~ `"},{"version":"~master","commitID":"` ~ A ~ `"},
		{"version":"0.9.0"}]}`);
	assert(s.repository == "git+https://github.com/o/p.d.git");
	assert(s.releases.list.length == 1);
	assert(s.releases.versionOf(Commit(A)).get.text == "1.0.0");

	assert(parseSource(`{"repository":{"kind":"github","owner":"o","project":"p\" x=\""},"versions":[]}`)
		.repository is null);
	assert(parseSource(`{"repository":{"kind":"other","owner":"o","project":"p"},"versions":[]}`)
		.repository is null);
}
