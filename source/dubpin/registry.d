/// Package version lookups on the DUB registry.
module dubpin.registry;

import std.algorithm.sorting : sort;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.typecons : Nullable, nullable;
import std.uri : encodeComponent;
import ddcurl.http : HTTPClient, HTTPResponse;
import dubpin.semver;

/// Default registry.
enum DEFAULT_REGISTRY = "https://code.dlang.org";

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
		HTTPResponse res = http.get("/api/packages/" ~ encodeComponent(pkg) ~ "/info?minimize=true");
		if (res.code == 404)
			throw new Exception("Package not found on registry: " ~ pkg);
		if (res.code != 200)
			throw new Exception("Registry returned HTTP " ~ codeText(res.code) ~ " for " ~ pkg);

		SemVer[] list = parseVersions(res.text);
		cache[pkg] = list;
		return list;
	}

	/// Newest version of pkg, including pre-releases if pre is set and only
	/// those compatible with series if not null, or null if none.
	Nullable!SemVer latest(string pkg, bool pre, const(SemVer) *series = null)
	{
		const(SemVer)[] list = versions(pkg);
		foreach_reverse (ref const SemVer v; list)
		{
			if (pre == false && v.prerelease) continue;
			if (series && compatible(*series, v) == false) continue;
			return nullable(cast(SemVer)v);
		}
		return Nullable!SemVer.init;
	}

private:
	HTTPClient http;
	SemVer[][string] cache;
}

/// Sorted versions from a package info response, skipping branches and malformed entries.
private SemVer[] parseVersions(string body)
{
	JSONValue j;
	try j = parseJSON(body);
	catch (JSONException e) throw new Exception("Invalid registry response: " ~ e.msg);

	if (j.type != JSONType.object)
		throw new Exception("Invalid registry response: not an object");
	const(JSONValue) *jversions = "versions" in j;
	if (jversions is null || jversions.type != JSONType.array)
		throw new Exception("Invalid registry response: missing versions");

	SemVer[] list;
	foreach (ref const JSONValue jv; jversions.array)
	{
		if (jv.type != JSONType.object) continue;
		if (const(JSONValue) *jver = "version" in jv)
		{
			if (jver.type != JSONType.string) continue;
			Nullable!SemVer v = parseSemVer(jver.str);
			if (v.isNull == false) list ~= v.get;
		}
	}
	list.sort();
	return list;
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
